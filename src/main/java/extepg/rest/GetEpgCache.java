package extepg.rest;

import com.fasterxml.jackson.core.JsonEncoding;
import com.fasterxml.jackson.core.JsonFactory;
import com.fasterxml.jackson.core.JsonGenerator;
import extepg.common.EpgMergeVersion;
import extepg.common.ShutdownState;
import io.agroal.api.AgroalDataSource;
import io.quarkus.logging.Log;
import io.smallrye.common.annotation.RunOnVirtualThread;
import jakarta.inject.Inject;
import jakarta.inject.Singleton;
import jakarta.ws.rs.GET;
import jakarta.ws.rs.HeaderParam;
import jakarta.ws.rs.Path;
import jakarta.ws.rs.Produces;
import jakarta.ws.rs.core.HttpHeaders;
import jakarta.ws.rs.core.StreamingOutput;
import org.jboss.resteasy.reactive.RestResponse;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.concurrent.locks.ReentrantLock;
import java.util.zip.GZIPInputStream;
import java.util.zip.GZIPOutputStream;

/**
 * Titel, Kurztext und Beschreibung aller Sendungen für die VDR-Plugins, als JSON-Objekt
 * {@code {"<channel_id>.<event_id>": {"title": …, "short_text": …, "description": …}, …}}.
 * <p>
 * Das JSON ist mehrere zehn MB groß. Es wird deshalb zeilenweise aus der Datenbank gelesen, direkt gzip-komprimiert
 * und nur komprimiert im Speicher gehalten. Beim Abruf wird es beim Schreiben der Antwort entpackt; Clients, die gzip
 * annehmen, bekommen die komprimierten Daten direkt (das Plugin kann kein gzip).
 */
@Path("/getepgcache")
@RunOnVirtualThread
@Singleton
public class GetEpgCache {

    static final String TEXT_UTF8 = "text/plain; charset=UTF-8";

    private static final String SQL = """
            SELECT em.channel_id || '.' || coalesce(em.vdr_event_id, em.xmltv_event_id),
                   em.title,
                   coalesce(em.short_text, ''),
                   coalesce(em.description, '')
            FROM epg_merge em
            WHERE em.title IS NOT NULL
              AND coalesce(em.vdr_event_id, em.xmltv_event_id) IS NOT NULL
            """;

    private static final int FETCH_SIZE = 2000;
    private static final int BUFFER_SIZE = 64 * 1024;
    private static final JsonFactory JSON_FACTORY = new JsonFactory();

    private final ReentrantLock refreshLock = new ReentrantLock();
    @SuppressWarnings("CdiInjectionPointsInspection")
    @Inject
    AgroalDataSource dataSource;

    @Inject
    EpgMergeVersion epgMergeVersion;

    private volatile Cached cache;

    @GET
    @RunOnVirtualThread
    @Produces(TEXT_UTF8)
    public RestResponse<?> getEpgCache(@HeaderParam(HttpHeaders.ACCEPT_ENCODING) String acceptEncoding) {
        Log.trace("getepgcache");

        Cached cached = cache;
        if (cached != null && cached.version() == epgMergeVersion.get()) {
            return respond(cached.gzip(), acceptEncoding);
        }

        refreshLock.lock();
        try {
            long currentVersion = epgMergeVersion.get();
            cached = cache;
            if (cached != null && cached.version() == currentVersion) {
                return respond(cached.gzip(), acceptEncoding);
            }

            long sequence = epgMergeVersion.writeSequence();
            byte[] gzip = load();

            if (epgMergeVersion.isStable(sequence)) {
                cache = new Cached(currentVersion, gzip);
            } else {
                epgMergeVersion.markServedDuringWrite();
            }

            return respond(gzip, acceptEncoding);
        } catch (Exception e) {
            ShutdownState.logError("Error executing SQL statement", e);
            return RestResponse.serverError();
        } finally {
            refreshLock.unlock();
        }
    }

    /**
     * Antwort aus gzip-komprimierten Daten: komprimiert, wenn der Client gzip annimmt, sonst beim Senden entpackt.
     */
    static RestResponse<?> respond(byte[] gzip, String acceptEncoding) {
        if (acceptsGzip(acceptEncoding)) {
            return RestResponse.ResponseBuilder.ok(gzip)
                    .header(HttpHeaders.CONTENT_ENCODING, "gzip")
                    .header(HttpHeaders.VARY, HttpHeaders.ACCEPT_ENCODING)
                    .build();
        }

        StreamingOutput body = out -> {
            try (GZIPInputStream in = new GZIPInputStream(new ByteArrayInputStream(gzip), BUFFER_SIZE)) {
                in.transferTo(out);
            }
        };
        return RestResponse.ResponseBuilder.ok(body)
                .header(HttpHeaders.VARY, HttpHeaders.ACCEPT_ENCODING)
                .build();
    }

    static boolean acceptsGzip(String acceptEncoding) {
        if (acceptEncoding == null) {
            return false;
        }
        for (String part : acceptEncoding.split(",")) {
            String[] params = part.trim().split(";");
            if (!params[0].trim().equalsIgnoreCase("gzip")) {
                continue;
            }
            for (int i = 1; i < params.length; i++) {
                String param = params[i].replace(" ", "");
                if (param.equalsIgnoreCase("q=0") || param.matches("(?i)q=0\\.0*")) {
                    return false;
                }
            }
            return true;
        }
        return false;
    }

    /**
     * Liest das EPG zeilenweise (Cursor) und schreibt das JSON direkt in einen gzip-Strom: im Speicher liegt nie das
     * unkomprimierte JSON.
     */
    private byte[] load() throws SQLException, IOException {
        ByteArrayOutputStream bytes = new ByteArrayOutputStream(1024 * 1024);

        try (Connection con = dataSource.getConnection()) {
            boolean autoCommit = con.getAutoCommit();
            con.setAutoCommit(false); // sonst liest der Treiber trotz fetchSize alle Zeilen auf einmal
            try (PreparedStatement ps = con.prepareStatement(SQL)) {
                ps.setFetchSize(FETCH_SIZE);

                try (ResultSet rs = ps.executeQuery();
                     JsonGenerator json = JSON_FACTORY.createGenerator(
                             new GZIPOutputStream(bytes, BUFFER_SIZE), JsonEncoding.UTF8)) {
                    json.writeStartObject();
                    while (rs.next()) {
                        json.writeFieldName(rs.getString(1));
                        json.writeStartObject();
                        json.writeStringField("title", rs.getString(2));
                        json.writeStringField("short_text", rs.getString(3));
                        json.writeStringField("description", rs.getString(4));
                        json.writeEndObject();
                    }
                    json.writeEndObject();
                }
            } finally {
                con.rollback(); // nur gelesen
                con.setAutoCommit(autoCommit);
            }
        }

        return bytes.toByteArray();
    }

    private record Cached(long version, byte[] gzip) {
    }
}
