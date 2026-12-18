package extepg.rest;

import extepg.common.ShutdownState;
import io.quarkus.logging.Log;
import io.smallrye.common.annotation.RunOnVirtualThread;
import jakarta.inject.Inject;
import jakarta.ws.rs.POST;
import jakarta.ws.rs.Path;
import org.apache.commons.lang3.StringUtils;
import org.jboss.resteasy.reactive.RestHeader;
import org.jboss.resteasy.reactive.RestResponse;

@Path("/insertvdrepg")
public class InsertVdrEpg {

    @Inject
    RestDb db;

    @POST
    @RunOnVirtualThread
    public RestResponse<Void> allParams(@RestHeader("X-ChannelId") String channelId, String body) {
        Log.tracef("insertvdrepg for channelId: %s", channelId);

        if (channelId == null || channelId.isBlank()) {
            Log.warn("rejected insertvdrepg without X-ChannelId");
            return RestResponse.status(400);
        }

        // Ohne DbLock: ein Upsert je Kanal verträgt sich mit den Jobs (Merge liest einen Snapshot), mit der
        // Sperre warten die Anfragen während Merge, Suchtimern usw. und die EPG-Queue im Plugin läuft über
        boolean ok = db.call("insert_vdr_epg " + channelId, "call insert_vdr_epg(?,?)", false, cs -> {
            cs.setString(1, channelId);
            cs.setString(2, RestDb.withoutNul(body));
        });

        if (ok) {
            return RestResponse.ok();
        }

        if (!ShutdownState.isStopping()) {
            Log.error(StringUtils.abbreviate(body, 2000));
        }

        return RestResponse.serverError();
    }
}
