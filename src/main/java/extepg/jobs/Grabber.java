package extepg.jobs;

import extepg.common.DbLock;
import extepg.common.ShutdownState;
import extepg.grabber.epg.HttpClients;
import extepg.grabber.epg.Sample1;
import extepg.grabber.epg.WebMagentatvDE;
import extepg.json.Mapper;
import io.agroal.api.AgroalDataSource;
import io.quarkus.logging.Log;
import io.quarkus.runtime.ShutdownEvent;
import io.quarkus.runtime.StartupEvent;
import jakarta.annotation.Priority;
import jakarta.enterprise.context.ApplicationScoped;
import jakarta.enterprise.event.Observes;
import jakarta.inject.Inject;
import org.apache.commons.lang3.tuple.ImmutablePair;
import org.apache.commons.lang3.tuple.Pair;
import org.eclipse.microprofile.config.inject.ConfigProperty;

import java.net.http.HttpClient;
import java.sql.CallableStatement;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneId;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.function.Function;
import java.util.function.Supplier;

@ApplicationScoped
public class Grabber {
    private static final DateTimeFormatter LOG_TIME_FORMAT = DateTimeFormatter.ofPattern("dd.MM.yyyy HH:mm:ss z");
    private final HttpClient httpClient = HttpClients.create();
    private final ScheduledExecutorService scheduler = Executors.newSingleThreadScheduledExecutor(
            Thread.ofPlatform().name("grabber").daemon(true).factory());
    private final Map<String, Long> reportedSkips = new ConcurrentHashMap<>();

    @Inject
    AgroalDataSource dataSource;

    @ConfigProperty(name = "grabber.web.magentatv.de")
    String grabber1Enabled;

    @ConfigProperty(name = "grabber.web.magentatv.de.waittime")
    String grabber1WaitTime;

    @ConfigProperty(name = "grabber.sample1")
    String grabber2Enabled;

    @ConfigProperty(name = "grabber.sample1.waittime")
    String grabber2WaitTime;

    @ConfigProperty(name = "grabber.debug", defaultValue = "false")
    boolean grabberDebug;

    public Grabber() {
    }

    private static String formatEpoch(long epochSeconds) {
        return Instant.ofEpochSecond(epochSeconds).atZone(ZoneId.systemDefault()).format(LOG_TIME_FORMAT);
    }

    void startup(@Observes @Priority(10) StartupEvent event) {
        if (!grabberDebug) {
            deleteDebugInput();
        }

        if (!Boolean.parseBoolean(grabber1Enabled)) {
            // cleanup database
            Log.info("Grabber web.magentatv.de disabled. Cleanup channels and EPG.");
            cleanupGrabber("web.magentatv.de", "internal1");
        }

        if (!Boolean.parseBoolean(grabber2Enabled)) {
            // cleanup database
            Log.info("Grabber sample1 disabled. Cleanup channels and EPG.");
            cleanupGrabber("sample1", "internal2");
        }

        Runnable internalGrabberTask = new Runnable() {
            @Override
            public void run() {
                if (Boolean.parseBoolean(grabber1Enabled)) {
                    try {
                        startGrabberInternalGrabber1();
                    } catch (Throwable t) {
                        ShutdownState.logError("Error in grabber web.magentatv.de", t);
                    }
                } else {
                    Log.debug("Grabber web.magentatv.de disabled. Internal grabber will not be executed");
                }

                if (Boolean.parseBoolean(grabber2Enabled)) {
                    try {
                        startGrabberInternalGrabber2();
                    } catch (Throwable t) {
                        ShutdownState.logError("Error in grabber sample1", t);
                    }
                } else {
                    Log.debug("Grabber sample1 disabled. Internal grabber will not be executed");
                }
            }
        };

        scheduler.scheduleWithFixedDelay(internalGrabberTask, 10, 10 * 60, TimeUnit.SECONDS);
    }

    void shutdown(@Observes ShutdownEvent event) {
        scheduler.shutdownNow();
        httpClient.shutdownNow();
    }

    private boolean allowedToStartGrab(String grabberName, String grabberWaitConfig) {
        long waitHours;
        if ("web.magentatv.de".equalsIgnoreCase(grabberName)) {
            waitHours = Long.parseLong(grabber1WaitTime);
        } else if ("sample1".equalsIgnoreCase(grabberName)) {
            waitHours = Long.parseLong(grabber2WaitTime);
        } else {
            return false;
        }

        long lastGrab = 0;

        try (Connection con = dataSource.getConnection();
             PreparedStatement ps = con.prepareStatement("SELECT value FROM status WHERE key = ?")) {

            ps.setString(1, grabberWaitConfig);
            ResultSet rs = ps.executeQuery();
            while (rs.next()) {
                lastGrab = Long.parseLong(rs.getString("value"));
            }
        } catch (Exception e) {
            ShutdownState.logError("Error executing SQL statement", e);
        }

        long nextGrab = lastGrab + 60 * 60L * waitHours;
        if (nextGrab < System.currentTimeMillis() / 1000L) {
            return true;
        }

        String message = "Grabber " + grabberName + " skipped: last run " + formatEpoch(lastGrab)
                + ", wait time " + waitHours + " h, next run after " + formatEpoch(nextGrab);

        Long reported = reportedSkips.put(grabberName, lastGrab);
        if (reported == null || reported != lastGrab) {
            Log.info(message);
        } else {
            Log.debug(message);
        }

        return false;
    }

    private void updateLastGrab(String grabberWaitTime) {
        try (Connection con = dataSource.getConnection();
             CallableStatement cs = con.prepareCall("call update_lastgrab(?, ?)")) {

            cs.setString(1, grabberWaitTime);
            cs.setLong(2, System.currentTimeMillis() / 1000L);
            cs.executeUpdate();
        } catch (Exception e) {
            ShutdownState.logError("Error executing SQL statement", e);
        }
    }

    private void startGrabberInternalGrabber1() {
        if (!allowedToStartGrab("web.magentatv.de", "last_grab_internal1")) {
            return;
        }

        WebMagentatvDE grabber = new WebMagentatvDE(httpClient);
        runGrabber(1, "web.magentatv.de", "last_grab_internal1", "insert_epg_internalgrabber1", "playbilllist",
                grabber::getChannels, siteId -> grabber.getEpg(LocalDate.now(), siteId));
    }

    private void startGrabberInternalGrabber2() {
        if (!allowedToStartGrab("sample1", "last_grab_internal2")) {
            return;
        }

        Sample1 grabber = new Sample1(httpClient);
        runGrabber(2, "sample1", "last_grab_internal2", "insert_epg_internalgrabber2", "all",
                grabber::getChannels, grabber::getEpg);
    }

    private void runGrabber(int number, String source, String lastGrabKey, String insertProc, String dataField,
                            Supplier<String> channels, Function<String, String> epg) {
        String name = "Internal Grabber " + number;
        Log.infof("Start %s", name);

        Instant start = Instant.now();

        String channelList = channels.get();
        if (channelList == null) {
            Log.errorf("Channel list is null, %s will not be executed", name);
            return;
        }

        DbLock.lock.lock();
        try (Connection con = dataSource.getConnection();
             CallableStatement cs = con.prepareCall("call extractChannelFromInternalGrabber(?, ?::jsonb)")) {

            cs.setInt(1, number);
            cs.setString(2, channelList);
            cs.executeUpdate();
        } catch (Exception e) {
            ShutdownState.logError("Error executing SQL statement", e);
        } finally {
            DbLock.lock.unlock();
        }

        List<Pair<String, String>> grabList = readGrabList(source);
        if (grabList == null) {
            Log.warnf("%s: grab list could not be read, will retry with the next cycle", name);
            return;
        }
        int successCount = 0;

        for (Pair<String, String> pair : grabList) {
            if (ShutdownState.isStopping() || Thread.currentThread().isInterrupted()) {
                Log.infof("%s: shutting down, grab aborted", name);
                return;
            }

            Log.infof("Grabbing EPG for channel (%s): %s", name, pair.getRight());

            String epgJson = epg.apply(pair.getLeft());

            if (!Mapper.hasNonEmptyArray(epgJson, dataField)) {
                Log.warnf("No valid EPG data for channel (%s) %s, keeping existing data", name, pair.getRight());
                continue;
            }

            DbLock.lock.lock();
            try (Connection con = dataSource.getConnection();
                 CallableStatement cs = con.prepareCall("call " + insertProc + "(?, ?::jsonb)")) {

                if (grabberDebug) {
                    saveDebugInput(con, "internal" + number, epgJson);
                }

                cs.setString(1, pair.getLeft());
                cs.setString(2, epgJson);
                cs.executeUpdate();
                successCount++;
            } catch (Exception e) {
                ShutdownState.logError("Error executing SQL statement", e);
            } finally {
                DbLock.lock.unlock();
            }
        }

        long duration = Duration.between(start, Instant.now()).toMillis();

        if (grabList.isEmpty() || successCount > 0) {
            updateLastGrab(lastGrabKey);
        } else {
            Log.warnf("%s: no channel could be grabbed, will retry with the next cycle", name);
        }

        Log.infof("%s finished in %s ms", name, duration);
    }

    private List<Pair<String, String>> readGrabList(String source) {
        List<Pair<String, String>> grabList = new ArrayList<>();

        String sql = """
                SELECT xc.ext_id,
                       string_agg(DISTINCT coalesce(cm.channel_name, cm.channel_id), ', ' ORDER BY coalesce(cm.channel_name, cm.channel_id))
                FROM channel_mapping cm
                JOIN xmltv_channel xc ON cm.ext_id = xc.ext_id AND cm.source = xc.source
                WHERE cm.source = ?
                GROUP BY xc.ext_id
                """;

        try (Connection con = dataSource.getConnection();
             PreparedStatement ps = con.prepareStatement(sql)) {

            ps.setString(1, source);
            try (ResultSet rs = ps.executeQuery()) {
                while (rs.next()) {
                    grabList.add(new ImmutablePair<>(rs.getString(1), rs.getString(2)));
                }
            }
        } catch (Exception e) {
            ShutdownState.logError("Error executing SQL statement", e);
            return null;
        }

        return grabList;
    }

    // letzte Eingabe eines internen Grabbers zur Fehlersuche, nur mit grabber.debug = enabled
    private void saveDebugInput(Connection con, String debugName, String input) {
        try (PreparedStatement del = con.prepareStatement("delete from debug_grabber_xml where grabber = ?");
             PreparedStatement ins = con.prepareStatement("insert into debug_grabber_xml (grabber, value) values (?, ?)")) {
            del.setString(1, debugName);
            del.executeUpdate();
            ins.setString(1, debugName);
            ins.setString(2, input);
            ins.executeUpdate();
        } catch (Exception e) {
            ShutdownState.logError("Error saving debug input of " + debugName, e);
        }
    }

    private void deleteDebugInput() {
        try (Connection con = dataSource.getConnection();
             PreparedStatement ps = con.prepareStatement("delete from debug_grabber_xml")) {
            ps.executeUpdate();
        } catch (Exception e) {
            ShutdownState.logError("Error executing SQL statement", e);
        }
    }

    private void cleanupGrabber(String name, String debugName) {
        DbLock.lock.lock();
        try {
            try (Connection con = dataSource.getConnection();
                 PreparedStatement cs1 = con.prepareStatement("delete from xmltv_epg where xmltv_channel_id in (select id from xmltv_channel xc where xc.source = ?)");
                 PreparedStatement cs2 = con.prepareStatement("delete from xmltv_channel where source = ?");
                 PreparedStatement cs3 = con.prepareStatement("delete from debug_grabber_xml where grabber = ?")) {

                cs1.setString(1, name);
                cs1.executeUpdate();

                cs2.setString(1, name);
                cs2.executeUpdate();

                cs3.setString(1, debugName);
                cs3.executeUpdate();
            } catch (Exception e) {
                ShutdownState.logError("Error executing SQL statement", e);
            }
        } finally {
            DbLock.lock.unlock();
        }

    }
}
