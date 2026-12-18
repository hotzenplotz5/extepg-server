package extepg.rest;

import extepg.common.AfterCommitPublisher;
import extepg.common.ShutdownState;
import io.quarkus.logging.Log;
import io.smallrye.common.annotation.RunOnVirtualThread;
import jakarta.inject.Inject;
import jakarta.ws.rs.POST;
import jakarta.ws.rs.Path;
import org.apache.commons.lang3.StringUtils;
import org.jboss.resteasy.reactive.RestResponse;

@Path("/timerupdate")
public class TimerUpdate {

    @Inject
    RestDb db;

    @Inject
    AfterCommitPublisher afterCommitPublisher;

    @POST
    @RunOnVirtualThread
    public RestResponse<Void> allParams(String body) {
        Log.tracef("timerupdate: %s", body);

        boolean ok = db.call("update_timer", "call update_timer(?)", false, cs -> {
            cs.setString(1, RestDb.withoutNul(body));
        });

        if (ok) {
            afterCommitPublisher.publish("TimerUpdate", "VDR");
            return RestResponse.ok();
        }

        if (!ShutdownState.isStopping()) {
            Log.error(StringUtils.abbreviate(body, 2000));
        }

        return RestResponse.serverError();
    }
}
