package extepg.jobs;

import extepg.VDRTrigger;
import extepg.common.*;
import io.agroal.api.AgroalDataSource;
import io.quarkus.logging.Log;
import io.quarkus.runtime.ShutdownEvent;
import io.quarkus.runtime.StartupEvent;
import jakarta.annotation.Priority;
import jakarta.enterprise.context.ApplicationScoped;
import jakarta.enterprise.event.Observes;
import jakarta.inject.Inject;

import java.sql.CallableStatement;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Objects;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.function.Supplier;

@ApplicationScoped
public class EpgTasks {
    private static final Duration ALL_EPG_CACHE_IDLE = Duration.ofMinutes(30);
    private static final Duration TRIGGER_INTERVAL = Duration.ofMinutes(30);
    /**
     * Suchtimer laufen auch ohne erkannte Änderung spätestens nach dieser Zeit: sie lesen weitere Tabellen (vdrs,
     * vdr_channels, vdr_epg ...), deren Änderungen die Zähler bewusst nicht erfassen.
     */
    private static final Duration SEARCHTIMER_MAX_INTERVAL = Duration.ofHours(1);
    private final ScheduledExecutorService scheduler = Executors.newSingleThreadScheduledExecutor(
            Thread.ofPlatform().name("epg-tasks").daemon(true).factory());

    @SuppressWarnings("CdiInjectionPointsInspection")
    @Inject
    AgroalDataSource dataSource;

    @Inject
    VDRTrigger vdrTrigger;

    @Inject
    EpgMergeVersion epgMergeVersion;

    @Inject
    AfterCommitPublisher afterCommitPublisher;

    @Inject
    AllEpgCache allEpgCache;

    private String lastFingerprint;
    /** Zählerstände beim letzten erfolgreichen Lauf des jeweiligen Schritts; null = noch nie. */
    private Counters fingerprintCounters;
    private Counters categoriesCounters;
    private Counters searchTimerCounters;
    private Instant lastSearchTimerRun;
    private boolean markAllPending = true;
    private Instant lastEpgCacheTrigger;

    public EpgTasks() {
    }

    void startup(@Observes @Priority(10) StartupEvent event) {
        Runnable epgTasks = () -> {
            epgMergeVersion.beginWrite();
            boolean changed = true;
            try {
                changed = runEpgCycle();
            } finally {
                epgMergeVersion.endWrite(changed);
            }

            boolean servedDuringWrite = epgMergeVersion.consumeServedDuringWrite();
            Instant now = Instant.now();
            if (changed || servedDuringWrite || lastEpgCacheTrigger == null
                    || !now.isBefore(lastEpgCacheTrigger.plus(TRIGGER_INTERVAL))) {
                lastEpgCacheTrigger = now;
                runSafely("triggerEpgCache", vdrTrigger::triggerEpgCache);
            }

            allEpgCache.expireIfIdle(ALL_EPG_CACHE_IDLE);
        };

        scheduler.scheduleWithFixedDelay(epgTasks, 0, 10, TimeUnit.MINUTES);
    }

    /**
     * Ein EPG-Zyklus. Aufräumen und Merge laufen immer (sie arbeiten nur, wenn es etwas zu tun gibt). Fingerprint,
     * fill_categories und Suchtimer lesen dagegen ganz epg_merge; sie laufen nur, wenn sich laut den Änderungszählern
     * (V17, Trigger in R__1_functions.sql) seit ihrem letzten Lauf etwas geändert hat.
     *
     * @return ob sich epg_merge geändert hat
     */
    private boolean runEpgCycle() {
        runSafely("epgCleanup", EpgTasks.this::epgCleanup);
        runSafely("epgMergeAll", EpgTasks.this::epgMergeAll);

        // nach Aufräumen und Merge lesen: spätere Änderungen erhöhen die Zähler weiter und fallen im nächsten Zyklus auf
        Counters counters = readCounters();
        runSafely("fillCategories", () -> fillCategories(counters));
        runSafely("executeSearchTimer", () -> executeSearchTimer(counters));
        return epgMergeChanged(counters);
    }

    /** Stände der Änderungszähler; ein Wert ist null, solange der Zähler nie erhöht wurde. */
    private record Counters(Long epgMerge, Long searchInputs) {
    }

    /** @return die aktuellen Zählerstände oder null, wenn sie nicht gelesen werden konnten (dann läuft alles) */
    private Counters readCounters() {
        try (Connection con = dataSource.getConnection();
             PreparedStatement ps = con.prepareStatement("""
                     select pg_sequence_last_value('epg_merge_change_seq'),
                            pg_sequence_last_value('searchtimer_input_change_seq')
                     """);
             ResultSet rs = ps.executeQuery()) {

            rs.next();
            return new Counters(rs.getObject(1, Long.class), rs.getObject(2, Long.class));
        } catch (Exception e) {
            ShutdownState.logError("Error reading change counters", e);
            return null;
        }
    }

    private static boolean epgMergeUnchanged(Counters last, Counters current) {
        return last != null && current != null && Objects.equals(last.epgMerge(), current.epgMerge());
    }

    void shutdown(@Observes ShutdownEvent event) {
        scheduler.shutdownNow();
    }

    public void epgCleanup() {
        callLocked("epg cleanup", "call delete_outdated_epg()");
    }

    public void epgMergeAll() {
        callLockedPerChannel("epg mergeall", "call merge(?)", () -> {
            if (markAllPending) {
                try (Connection con = dataSource.getConnection();
                     CallableStatement cs = con.prepareCall("call epg_merge_mark_all()")) {
                    cs.execute();
                    markAllPending = false;
                } catch (Exception e) {
                    ShutdownState.logError("Error executing SQL statement epg_merge_mark_all", e);
                }
            }
            return queryChannelIds("select take_epg_merge_pending()");
        });
    }

    private void fillCategories(Counters counters) {
        if (epgMergeUnchanged(categoriesCounters, counters)) {
            Log.debug("fill categories: epg_merge unchanged, skipped");
            return;
        }

        if (callLocked("fill categories", "call fill_categories()")) {
            categoriesCounters = counters;
        }
    }

    private boolean epgMergeChanged(Counters counters) {
        if (epgMergeUnchanged(fingerprintCounters, counters)) {
            Log.debug("epg_merge unchanged (change counter)");
            return false;
        }

        String fingerprint = null;
        try (Connection con = dataSource.getConnection();
             PreparedStatement ps = con.prepareStatement("select epg_merge_fingerprint()");
             ResultSet rs = ps.executeQuery()) {

            if (rs.next()) {
                fingerprint = rs.getString(1);
            }
        } catch (Exception e) {
            ShutdownState.logError("Error executing SQL statement epg_merge_fingerprint", e);
        }

        boolean changed = fingerprint == null || !fingerprint.equals(lastFingerprint);
        lastFingerprint = fingerprint;
        fingerprintCounters = fingerprint == null ? null : counters;
        Log.debugf("epg_merge %s", (changed ? "changed" : "unchanged"));
        return changed;
    }

    private void executeSearchTimer(Counters counters) {
        Instant now = Instant.now();
        if (epgMergeUnchanged(searchTimerCounters, counters)
                && Objects.equals(searchTimerCounters.searchInputs(), counters.searchInputs())
                && now.isBefore(lastSearchTimerRun.plus(SEARCHTIMER_MAX_INTERVAL))) {
            Log.debug("execute searchtimer: nothing changed, skipped");
            return;
        }

        if (callLocked("execute searchtimer", "call execute_all_searchtimer()")) {
            // Timer, die der Lauf selbst anlegt, zählen nicht (execute_all_searchtimer setzt extepg.skip_change_counter)
            searchTimerCounters = counters;
            lastSearchTimerRun = now;
        }

        afterCommitPublisher.publish("TimerUpdate", "SearchTimer");
        afterCommitPublisher.publish("SearchTimerUpdate", "SearchTimer");
    }

    /** @return ob der Aufruf ohne Fehler durchlief */
    private boolean callLocked(String name, String sql) {
        DbLock.lock.lock();
        try {
            Instant start = Instant.now();
            boolean ok = true;

            try (Connection con = dataSource.getConnection();
                 CallableStatement cs = con.prepareCall(sql)) {
                cs.executeUpdate();
            } catch (Exception e) {
                ShutdownState.logError("Error executing SQL statement " + name, e);
                ok = false;
            }

            Log.debugf("%s finished in %s ms", name, Duration.between(start, Instant.now()).toMillis());
            return ok;
        } finally {
            DbLock.lock.unlock();
        }
    }

    private void callLockedPerChannel(String name, String sql, Supplier<List<String>> channelSupplier) {
        List<Thread> threads = new ArrayList<>();

        DbLock.lock.lock();
        try {
            Instant start = Instant.now();
            List<String> channelIds = channelSupplier.get();
            if (channelIds.isEmpty()) {
                Log.debugf("%s: nothing to do", name);
                return;
            }

            for (String cid : channelIds) {
                threads.add(Thread.ofVirtual().start(() -> {
                    try (Connection con = dataSource.getConnection();
                         CallableStatement cs = con.prepareCall(sql)) {

                        cs.setString(1, cid);
                        cs.executeUpdate();
                    } catch (Exception e) {
                        ShutdownState.logError("Error executing SQL statement " + name + " for channel " + cid, e);
                        requeue(cid);
                    }
                }));
            }

            for (Thread th : threads) {
                try {
                    th.join();
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    break;
                }
            }

            Log.debugf("%s for %d channels finished in %s ms", name, channelIds.size(),
                    Duration.between(start, Instant.now()).toMillis());
        } finally {
            DbLock.lock.unlock();
        }
    }

    private void requeue(String channelId) {
        try (Connection con = dataSource.getConnection();
             PreparedStatement ps = con.prepareStatement(
                     "insert into epg_merge_pending (channel_id) values (?) on conflict do nothing")) {
            ps.setString(1, channelId);
            ps.executeUpdate();
        } catch (Exception e) {
            ShutdownState.logError("Error re-queueing channel " + channelId, e);
        }
    }

    private void runSafely(String name, Runnable job) {
        if (ShutdownState.isStopping()) {
            return;
        }

        try {
            job.run();
        } catch (Throwable t) {
            ShutdownState.logError("Error in timer job " + name, t);
        }
    }

    private List<String> queryChannelIds(String sql) {
        List<String> channelIds = new ArrayList<>();

        try (Connection con = dataSource.getConnection();
             PreparedStatement ps = con.prepareStatement(sql);
             ResultSet rs = ps.executeQuery()) {

            while (rs.next()) {
                channelIds.add(rs.getString(1));
            }
        } catch (Exception e) {
            ShutdownState.logError("Error executing SQL statement " + sql, e);
            return Collections.emptyList();
        }

        return channelIds;
    }
}
