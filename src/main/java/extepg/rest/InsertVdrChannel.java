package extepg.rest;

import extepg.common.ShutdownState;
import extepg.dao.GuiDao;
import io.quarkus.logging.Log;
import io.smallrye.common.annotation.RunOnVirtualThread;
import jakarta.inject.Inject;
import jakarta.ws.rs.POST;
import jakarta.ws.rs.Path;
import org.apache.commons.lang3.StringUtils;
import org.jboss.resteasy.reactive.RestResponse;

@Path("/insertvdrchannel")
public class InsertVdrChannel {

    @Inject
    RestDb db;

    @Inject
    GuiDao guiDao;

    @POST
    @RunOnVirtualThread
    public RestResponse<Void> allParams(String body) {
        Log.debug("insertvdrchannel");

        if (db.call("insert_vdr_channel", "call insert_vdr_channel(?)", false, cs -> cs.setString(1, RestDb.withoutNul(body)))) {
            // Kanalnamen und -gruppen der GUI kommen aus vdr_channels/channel_mapping
            guiDao.invalidateLookups();
            return RestResponse.ok();
        }

        if (!ShutdownState.isStopping()) {
            Log.error(StringUtils.abbreviate(body, 2000));
        }

        return RestResponse.serverError();
    }
}
