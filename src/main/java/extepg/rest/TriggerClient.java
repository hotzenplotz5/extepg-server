package extepg.rest;

import extepg.grabber.epg.HttpClients;
import io.quarkus.logging.Log;
import jakarta.annotation.PostConstruct;
import jakarta.annotation.PreDestroy;
import jakarta.enterprise.context.ApplicationScoped;

import java.net.URI;
import java.net.URLEncoder;
import java.net.http.*;
import java.nio.charset.StandardCharsets;
import java.time.Duration;

@ApplicationScoped
public class TriggerClient {
    private static final Duration TIMEOUT = Duration.ofSeconds(5);
    private static final Duration CALL_TIMEOUT = Duration.ofSeconds(15);
    private static final Duration POST_TIMEOUT = Duration.ofSeconds(120);
    private static final Duration POST_CALL_TIMEOUT = Duration.ofSeconds(180);
    private HttpClient client;

    public TriggerClient() {
    }

    private static void logStatus(String endpoint, String name, String host, String port, HttpResponse<String> response) {
        int status = response.statusCode();
        if (status >= 200 && status < 300) {
            return;
        }

        String msg = "VDR " + host + ":" + port + " answered " + status + " to /" + endpoint + "?name=" + name;
        if (status == 503) {
            Log.infof("%s (busy, will be retried with the next cycle)", msg);
        } else {
            Log.warnf("%s: %s", msg, response.body());
        }
    }

    @PostConstruct
    void init() {
        client = HttpClient.newBuilder().connectTimeout(TIMEOUT).build();
    }

    @PreDestroy
    void destroy() {
        if (client != null) {
            client.shutdownNow();
        }
    }

    public void trigger(String name, String host, String port) {
        try {
            String url = String.format("http://%s:%s/trigger?name=%s", host, port, URLEncoder.encode(name, StandardCharsets.UTF_8));
            HttpRequest request = HttpRequest.newBuilder()
                    .uri(URI.create(url))
                    .timeout(TIMEOUT)
                    .GET()
                    .build();

            HttpResponse<String> response = HttpClients.send(client, request, HttpResponse.BodyHandlers.ofString(), CALL_TIMEOUT);
            logStatus("trigger", name, host, port, response);
        } catch (Exception e) {
            // Client not available. That's okay.
            Log.debugf("Client not available: %s:%s: %s", host, port, e.getMessage());
        }
    }

    /**
     * Sendet einen Body an den VDR. Der Body muss eine feste Länge haben (Content-Length): der HTTP-Server im Plugin
     * nimmt keine chunked übertragenen Anfragen an. Ist {@code contentEncoding} gesetzt (z. B. {@code gzip}), wird
     * es als Content-Encoding mitgeschickt; der Body muss dann schon so kodiert sein.
     */
    public void triggerPost(String name, HttpRequest.BodyPublisher payload, String contentEncoding, String host, String port) {
        try {
            String url = String.format("http://%s:%s/triggerpost?name=%s", host, port, URLEncoder.encode(name, StandardCharsets.UTF_8));
            HttpRequest.Builder builder = HttpRequest.newBuilder()
                    .uri(URI.create(url))
                    .timeout(POST_TIMEOUT)
                    .POST(payload);
            if (contentEncoding != null) {
                builder.header("Content-Encoding", contentEncoding);
            }
            HttpRequest request = builder.build();

            HttpResponse<String> response = HttpClients.send(client, request, HttpResponse.BodyHandlers.ofString(), POST_CALL_TIMEOUT);
            logStatus("triggerpost", name, host, port, response);
        } catch (HttpConnectTimeoutException e) {
            Log.debugf("Client not available: %s:%s: %s", host, port, e.getMessage());
        } catch (HttpTimeoutException e) {
            Log.warnf("VDR %s:%s did not answer /triggerpost?name=%s in time: %s", host, port, name, e.getMessage());
        } catch (Exception e) {
            Log.debugf("Client not available: %s:%s: %s", host, port, e.getMessage());
        }
    }

}
