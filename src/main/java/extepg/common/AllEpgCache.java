package extepg.common;

import io.agroal.api.AgroalDataSource;
import jakarta.enterprise.context.ApplicationScoped;
import jakarta.inject.Inject;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Duration;
import java.util.concurrent.locks.ReentrantLock;
import java.util.zip.GZIPOutputStream;

@ApplicationScoped
public class AllEpgCache {

    private static final int FETCH_SIZE = 10;
    private static final int BUFFER_SIZE = 64 * 1024;

    private final ReentrantLock refreshLock = new ReentrantLock();

    @SuppressWarnings("CdiInjectionPointsInspection")
    @Inject
    AgroalDataSource dataSource;

    @Inject
    EpgMergeVersion epgMergeVersion;

    private volatile Cached cache;
    private volatile long lastAccessNanos;

    /**
     * Das komplette EPG (Format von epg.data) gzip-komprimiert: unkomprimiert ist es mehrere zehn MB groß und bliebe
     * nach einem Abruf bis zu {@code expireIfIdle} im Speicher.
     */
    public byte[] get(boolean forceRenew) {
        lastAccessNanos = System.nanoTime();
        Cached cached = cache;
        if (!forceRenew && cached != null && cached.version() == epgMergeVersion.get()) {
            return cached.gzip();
        }

        long seenGeneration = cached == null ? -1 : cached.generation();
        refreshLock.lock();
        try {
            long currentVersion = epgMergeVersion.get();
            cached = cache;
            if (cached != null && cached.version() == currentVersion
                    && (!forceRenew || cached.generation() != seenGeneration)) {
                return cached.gzip();
            }

            long sequence = epgMergeVersion.writeSequence();
            byte[] epg = load();
            if (epgMergeVersion.isStable(sequence)) {
                cache = new Cached(currentVersion, cached == null ? 0 : cached.generation() + 1, epg);
            }
            return epg;
        } finally {
            refreshLock.unlock();
        }
    }

    /**
     * Gibt den Speicher des kompletten EPG frei, wenn er länger nicht abgerufen wurde
     * (getallepg wird nur selten benutzt, das EPG ist aber mehrere MB groß).
     */
    public void expireIfIdle(Duration idle) {
        if (cache != null && System.nanoTime() - lastAccessNanos > idle.toNanos() && refreshLock.tryLock()) {
            try {
                cache = null;
            } finally {
                refreshLock.unlock();
            }
        }
    }

    /**
     * Liest das EPG kanalweise (wie get_all_epg_data, aber ohne den ganzen Text auf einmal) und schreibt es direkt
     * gzip-komprimiert in den Speicher.
     */
    private byte[] load() {
        ByteArrayOutputStream bytes = new ByteArrayOutputStream(1024 * 1024);

        try (Connection con = dataSource.getConnection()) {
            boolean autoCommit = con.getAutoCommit();
            con.setAutoCommit(false); // sonst liest der Treiber trotz fetchSize alle Zeilen auf einmal
            try (PreparedStatement ps = con.prepareStatement("""
                    select get_epg_data_channelid(channel_id)
                      from (select distinct channel_id from channel_mapping) c
                     order by channel_id
                    """)) {
                ps.setFetchSize(FETCH_SIZE);

                try (ResultSet rs = ps.executeQuery();
                     GZIPOutputStream gzip = new GZIPOutputStream(bytes, BUFFER_SIZE)) {
                    while (rs.next()) {
                        // UTF-8-Bytes direkt vom Treiber, ohne Zwischen-String
                        byte[] channelEpg = rs.getBytes(1);
                        if (channelEpg != null) {
                            gzip.write(channelEpg);
                        }
                    }
                }
            } finally {
                con.rollback(); // nur gelesen
                con.setAutoCommit(autoCommit);
            }
        } catch (SQLException | IOException e) {
            ShutdownState.logError("Error executing SQL statement", e);
            throw new IllegalStateException("EPG could not be read: " + e.getMessage(), e);
        }

        return bytes.toByteArray();
    }

    private record Cached(long version, long generation, byte[] gzip) {
    }
}
