package extepg.rest;

import com.fasterxml.jackson.core.JsonEncoding;
import com.fasterxml.jackson.core.JsonFactory;
import com.fasterxml.jackson.core.JsonGenerator;
import extepg.common.ShutdownState;
import extepg.json.Mapper;
import io.agroal.api.AgroalDataSource;
import io.quarkus.logging.Log;
import io.smallrye.common.annotation.RunOnVirtualThread;
import jakarta.inject.Inject;
import jakarta.ws.rs.HeaderParam;
import jakarta.ws.rs.POST;
import jakarta.ws.rs.Path;
import jakarta.ws.rs.core.HttpHeaders;
import org.jboss.resteasy.reactive.RestQuery;
import org.jboss.resteasy.reactive.RestResponse;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.FilterOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.io.UncheckedIOException;
import java.net.http.HttpRequest;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.concurrent.locks.ReentrantLock;
import java.util.zip.GZIPInputStream;
import java.util.zip.GZIPOutputStream;

@Path("/collectedepg")
public class CollectedEpg {

    /**
     * Die Antwort für einen VDR enthält nach dessen Neustart fast das ganze EPG seiner Kanäle (mehrere zehn MB). Damit
     * gleichzeitig startende VDRs den Speicher nicht mehrfach belegen, wird immer nur eine Antwort aufgebaut und
     * gesendet; die übrigen warten (fair, in Reihenfolge des Eingangs). Der VDR bekommt die Antwort ohnehin asynchron.
     */
    private static final ReentrantLock SEND_LOCK = new ReentrantLock(true);

    /** Namen der vier Listen, in der Reihenfolge von classify_event_ids_rows.list (1 bis 4). */
    private static final String[] LISTS = {"epg_new_xmltv", "epg_unknown_xmltv", "epg_xmltv_vdr", "epg_new_vdr"};
    private static final int FETCH_SIZE = 20;
    /** work_mem für classify: reicht für die Sortierungen bei ~70.000 Sendungen (rund 10 MB); es läuft immer nur
     * eine Klassifizierung gleichzeitig (SEND_LOCK). */
    private static final String WORK_MEM = "64MB";
    private static final int BUFFER_SIZE = 64 * 1024;
    private static final JsonFactory JSON_FACTORY = new JsonFactory();

    @SuppressWarnings("CdiInjectionPointsInspection")
    @Inject
    AgroalDataSource dataSource;

    @Inject
    TriggerClient triggerClient;

    @POST
    @RunOnVirtualThread
    public RestResponse<Void> getCollectedEpgs(@RestQuery String vdr,
                                               @HeaderParam(HttpHeaders.ACCEPT_ENCODING) String acceptEncoding,
                                               String body) {
        Log.debugf("received collectedepg from %s", vdr);

        if (vdr == null || vdr.isBlank() || !Mapper.isJsonObject(body)) {
            return RestResponse.status(400);
        }

        String host;
        String port;

        try (Connection con = dataSource.getConnection();
             PreparedStatement ps = con.prepareStatement("select host, port from vdrs where name = ?")) {

            ps.setString(1, vdr);
            ResultSet rs = ps.executeQuery();
            if (!rs.next()) {
                Log.warnf("collectedepg from unknown VDR %s", vdr);
                return RestResponse.notFound();
            }

            host = rs.getString("host");
            port = rs.getString("port");
        } catch (Exception e) {
            ShutdownState.logError("Error executing SQL statement", e);
            return RestResponse.serverError();
        }

        // Neuere Plugins schicken Accept-Encoding: gzip und bekommen epgupdate dann komprimiert, ältere unkomprimiert.
        boolean gzip = GetEpgCache.acceptsGzip(acceptEncoding);
        Thread.ofVirtual().start(() -> {
            SEND_LOCK.lock();
            try {
                classifyAndSend(vdr, body, gzip, host, port);
            } finally {
                SEND_LOCK.unlock();
            }
        });

        return RestResponse.ok();
    }

    private void classifyAndSend(String vdr, String body, boolean gzip, String host, String port) {
        CompressedBody result;
        try {
            result = classify(body);
        } catch (Exception e) {
            ShutdownState.logError("Error executing SQL statement", e);
            return;
        }

        if (result == null) {
            Log.debugf("collectedepg from %s: nothing to update", vdr);
            return;
        }

        Log.debugf("collectedepg from %s: sending %d bytes (%d compressed, sent %s)", vdr, result.length(),
                result.gzip().length, gzip ? "compressed" : "uncompressed");
        if (gzip) {
            triggerClient.triggerPost("epgupdate", HttpRequest.BodyPublishers.ofByteArray(result.gzip()), "gzip", host, port);
            return;
        }

        HttpRequest.BodyPublisher publisher = HttpRequest.BodyPublishers.fromPublisher(
                HttpRequest.BodyPublishers.ofInputStream(() -> {
                    try {
                        return new GZIPInputStream(new ByteArrayInputStream(result.gzip()), BUFFER_SIZE);
                    } catch (IOException e) {
                        throw new UncheckedIOException(e);
                    }
                }),
                result.length());
        triggerClient.triggerPost("epgupdate", publisher, null, host, port);
    }

    /**
     * Liest die vier Listen zeilenweise (eine Zeile je Liste und Kanal) und schreibt daraus das JSON
     * {@code {"epg_new_xmltv": {...}, "epg_unknown_xmltv": {...}, "epg_xmltv_vdr": {...}, "epg_new_vdr": {...}}}
     * direkt gzip-komprimiert in den Speicher. Die unkomprimierte Länge wird mitgezählt, weil der VDR eine
     * Content-Length braucht. Sind alle Listen leer, wird nichts gesendet (null).
     * <p>
     * Je Liste eine eigene Abfrage: PostgreSQL lässt dabei die Zweige der anderen Listen weg, und es ist kein
     * ORDER BY über das ganze Ergebnis nötig. Das hatte die großen jsonb-Werte nach einem VDR-Neustart jedes Mal auf
     * Platte sortiert (Temp-Dateien).
     */
    private CompressedBody classify(String body) throws SQLException, IOException {
        ByteArrayOutputStream gzip = new ByteArrayOutputStream(256 * 1024);
        CountingOutputStream counter = new CountingOutputStream(new GZIPOutputStream(gzip, BUFFER_SIZE));
        boolean anyRow = false;
        String input = RestDb.withoutNul(body);

        try (Connection con = dataSource.getConnection()) {
            boolean autoCommit = con.getAutoCommit();
            con.setAutoCommit(false); // sonst liest der Treiber trotz fetchSize alle Zeilen auf einmal
            try (JsonGenerator json = JSON_FACTORY.createGenerator(counter, JsonEncoding.UTF8)) {
                try (Statement st = con.createStatement()) {
                    // die Sortierungen für jsonb_agg(... ORDER BY ...) sonst auf Platte; gilt nur für diese Transaktion
                    st.execute("set local work_mem = '" + WORK_MEM + "'");
                }

                json.writeStartObject();
                for (int list = 1; list <= LISTS.length; list++) {
                    json.writeObjectFieldStart(LISTS[list - 1]);
                    // Listennummer als Literal, damit der Planer die übrigen Zweige sicher entfernt
                    try (PreparedStatement ps = con.prepareStatement(
                            "select r.channel_id, r.j::text from classify_event_ids_rows(?::jsonb) r where r.list = "
                                    + list)) {
                        ps.setFetchSize(FETCH_SIZE);
                        ps.setString(1, input);

                        try (ResultSet rs = ps.executeQuery()) {
                            while (rs.next()) {
                                anyRow = true;
                                json.writeFieldName(rs.getString(1));
                                json.writeRawValue(rs.getString(2));
                            }
                        }
                    }
                    json.writeEndObject();
                }
                json.writeEndObject();
            } finally {
                con.rollback(); // nur gelesen
                con.setAutoCommit(autoCommit);
            }
        }

        return anyRow ? new CompressedBody(gzip.toByteArray(), counter.count()) : null;
    }

    private record CompressedBody(byte[] gzip, long length) {
    }

    /** Zählt die geschriebenen (unkomprimierten) Bytes. */
    private static final class CountingOutputStream extends FilterOutputStream {
        private long count;

        CountingOutputStream(OutputStream out) {
            super(out);
        }

        @Override
        public void write(int b) throws IOException {
            out.write(b);
            count++;
        }

        @Override
        public void write(byte[] b, int off, int len) throws IOException {
            out.write(b, off, len);
            count += len;
        }

        long count() {
            return count;
        }
    }
}
