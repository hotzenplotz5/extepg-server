package extepg.rest;

import extepg.common.DbLock;
import extepg.common.ShutdownState;
import io.agroal.api.AgroalDataSource;
import io.quarkus.logging.Log;
import jakarta.enterprise.context.ApplicationScoped;
import jakarta.inject.Inject;
import org.jboss.resteasy.reactive.RestResponse;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Duration;
import java.time.Instant;
import java.util.regex.Pattern;

@ApplicationScoped
public class RestDb {

    private static final Pattern JSON_NUL = Pattern.compile("(?<!\\\\)((?:\\\\\\\\)*)\\\\u0000");

    @SuppressWarnings("CdiInjectionPointsInspection")
    @Inject
    AgroalDataSource dataSource;

    public static String withoutNul(String text) {
        if (text == null || (text.indexOf('\0') < 0 && !text.contains("\\u0000"))) {
            return text;
        }
        return JSON_NUL.matcher(text.replace("\0", "")).replaceAll("$1");
    }

    public boolean call(String name, String sql, boolean locked, Binder binder) {
        if (locked) {
            DbLock.lock.lock();
        }

        try (Connection con = dataSource.getConnection();
             PreparedStatement cs = con.prepareCall(sql)) {

            Instant start = Instant.now();

            binder.bind(cs);
            cs.executeUpdate();

            Log.tracef("%s finished in %d ms", name, Duration.between(start, Instant.now()).toMillis());
            return true;
        } catch (Exception e) {
            ShutdownState.logError("Error executing SQL statement " + name, e);
            return false;
        } finally {
            if (locked) {
                DbLock.lock.unlock();
            }
        }
    }

    public RestResponse<Void> callForResponse(String name, String sql, boolean locked, Binder binder) {
        return call(name, sql, locked, binder) ? RestResponse.ok() : RestResponse.serverError();
    }

    public RestResponse<String> queryForResponse(String name, String sql, Binder binder) {
        try (Connection con = dataSource.getConnection();
             PreparedStatement ps = con.prepareStatement(sql)) {

            binder.bind(ps);

            try (ResultSet result = ps.executeQuery()) {
                String value = result.next() ? result.getString(1) : null;
                return value != null ? RestResponse.ok(value) : RestResponse.ok();
            }
        } catch (Exception e) {
            ShutdownState.logError("Error executing SQL statement " + name, e);
            return RestResponse.serverError();
        }
    }

    @FunctionalInterface
    public interface Binder {
        void bind(PreparedStatement ps) throws SQLException;
    }
}
