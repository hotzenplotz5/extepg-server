package extepg.rest;

import extepg.common.AfterCommitPublisher;
import extepg.common.ShutdownState;
import io.quarkus.logging.Log;
import io.smallrye.common.annotation.RunOnVirtualThread;
import jakarta.inject.Inject;
import jakarta.ws.rs.POST;
import jakarta.ws.rs.Path;
import org.apache.commons.lang3.StringUtils;
import org.jboss.resteasy.reactive.RestHeader;
import org.jboss.resteasy.reactive.RestResponse;

import java.util.Set;

@Path("/marktimerupdate")
public class MarkTimerUpdate {

    private static final Set<String> VALID_MODS = Set.of("add", "upd", "del");
    @Inject
    RestDb db;
    @Inject
    AfterCommitPublisher afterCommitPublisher;

    @POST
    @RunOnVirtualThread
    public RestResponse<Void> allParams(@RestHeader("X-VDR") String vdr, @RestHeader("X-MOD") String change, String body) {
        Log.tracef("marktimerupdate: %s,%s, %s", vdr, change, body);

        if (vdr == null || vdr.isBlank() || change == null || !VALID_MODS.contains(change)) {
            Log.warnf("rejected marktimerupdate with invalid X-VDR or X-MOD: %s, %s", vdr, change);
            return RestResponse.status(400);
        }

        boolean ok = db.call("mark_update_timer", "call mark_update_timer(?, ?, ?)", false, cs -> {
            cs.setString(1, vdr);
            cs.setString(2, RestDb.withoutNul(body));
            cs.setString(3, change);
        });

        if (ok) {
            afterCommitPublisher.publish("TimerUpdate", "VDR");
            return RestResponse.ok();
        }

        // Body kann bis zu 100 MB groß sein: nur den Anfang loggen
        if (!ShutdownState.isStopping()) {
            Log.error(StringUtils.abbreviate(body, 2000));
        }

        return RestResponse.serverError();
    }
}
