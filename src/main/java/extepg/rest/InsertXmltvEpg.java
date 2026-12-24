package extepg.rest;

import io.quarkus.logging.Log;
import io.smallrye.common.annotation.RunOnVirtualThread;
import jakarta.inject.Inject;
import jakarta.ws.rs.POST;
import jakarta.ws.rs.Path;
import org.jboss.resteasy.reactive.RestQuery;
import org.jboss.resteasy.reactive.RestResponse;

@Path("/insertxmltvepg")
public class InsertXmltvEpg {

    @Inject
    RestDb db;

    @POST
    @RunOnVirtualThread
    public RestResponse<Void> allParams(@RestQuery String src, String body) {
        if (src == null || src.isEmpty()) {
            return RestResponse.status(400, "parameter src is required");
        }

        Log.debugf("insertxmltvepg (source: %s), body: %s", src, body.length());

        return db.callForResponse("insert_xml (source: " + src + ")", "call insert_xml(?, ?)", true, cs -> {
            cs.setString(1, src);
            cs.setString(2, RestDb.withoutNul(body));
        });
    }
}
