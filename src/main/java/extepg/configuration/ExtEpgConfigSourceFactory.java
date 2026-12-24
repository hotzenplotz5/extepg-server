package extepg.configuration;

import io.micrometer.common.util.StringUtils;
import io.quarkus.logging.Log;
import io.quarkus.runtime.Quarkus;
import io.smallrye.config.ConfigSourceContext;
import io.smallrye.config.ConfigSourceFactory;
import io.smallrye.config.PropertiesConfigSource;
import org.eclipse.microprofile.config.spi.ConfigSource;

import java.io.IOException;
import java.io.StringReader;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Collections;
import java.util.Map;
import java.util.Properties;

public class ExtEpgConfigSourceFactory implements ConfigSourceFactory {
    private static final String CONFIG_FILE = "/etc/extepg/extepg.properties";

    private static String decode(byte[] bytes) {
        try {
            return StandardCharsets.UTF_8.newDecoder()
                    .onMalformedInput(CodingErrorAction.REPORT)
                    .onUnmappableCharacter(CodingErrorAction.REPORT)
                    .decode(ByteBuffer.wrap(bytes))
                    .toString();
        } catch (CharacterCodingException e) {
            return new String(bytes, StandardCharsets.ISO_8859_1);
        }
    }

    private static long readWaitTime(Properties props, String key, long defaultValue, long minimum) {
        String value = props.getProperty(key);
        if (value == null || value.isBlank()) {
            return defaultValue;
        }

        try {
            long parsed = Long.parseLong(value.trim());
            if (parsed < minimum) {
                Log.warnf("%s = %s is below the minimum of %s, set default %s", key, parsed, minimum, defaultValue);
                return defaultValue;
            }
            return parsed;
        } catch (NumberFormatException e) {
            Log.errorf("%s = '%s' is not a number, set default %s", key, value.trim(), defaultValue);
            return defaultValue;
        }
    }

    @Override
    public Iterable<ConfigSource> getConfigSources(ConfigSourceContext context) {
        Map<String, String> properties = readPropertiesFromConfiguration();
        return Collections.singletonList(new PropertiesConfigSource(properties, "ExtEPG Properties", 275));
    }

    private Map<String, String> readPropertiesFromConfiguration() {
        // read the /etc/extepg/extepg.properties file and return it as a map
        Properties props = new Properties();
        try {
            props.load(new StringReader(decode(Files.readAllBytes(Path.of(CONFIG_FILE)))));
        } catch (IOException e) {
            Log.errorf("Could not read %s: %s", CONFIG_FILE, e);
            Quarkus.asyncExit(2);
        }

        Map<String, String> result = new java.util.HashMap<>();
        if (StringUtils.isBlank(props.getProperty("DB_USER"))) {
            Log.error("DB_USER is not set in /etc/extepg/extepg.properties");
            Quarkus.asyncExit(3);
        } else {
            result.put("DB_USER", props.getProperty("DB_USER").trim());
        }

        if (StringUtils.isBlank(props.getProperty("DB_PASS"))) {
            Log.error("DB_PASS is not set in /etc/extepg/extepg.properties");
            Quarkus.asyncExit(3);
        } else {
            result.put("DB_PASS", props.getProperty("DB_PASS").trim());
        }

        if (StringUtils.isBlank(props.getProperty("DB_HOST"))) {
            Log.info("DB_HOST is not set in /etc/extepg/extepg.properties, Set default to 127.0.0.1.");
            result.put("DB_HOST", "127.0.0.1");
        } else {
            result.put("DB_HOST", props.getProperty("DB_HOST").trim());
        }

        if (StringUtils.isBlank(props.getProperty("DB_PORT"))) {
            Log.info("DB_PORT is not set in /etc/extepg/extepg.properties, Set default to 5432.");
            result.put("DB_PORT", "5432");
        } else {
            result.put("DB_PORT", props.getProperty("DB_PORT").trim());
        }

        if (StringUtils.isBlank(props.getProperty("DB_SCHEMA"))) {
            Log.info("DB_SCHEMA is not set in /etc/extepg/extepg.properties, Set default to extepg.");
            result.put("DB_SCHEMA", "extepg");
        } else {
            result.put("DB_SCHEMA", props.getProperty("DB_SCHEMA").trim());
        }

        if (props.getProperty("grabber.web.magentatv.de") == null) {
            result.put("grabber.web.magentatv.de", "false");
        } else {
            result.put("grabber.web.magentatv.de", String.valueOf("enabled".equalsIgnoreCase(props.getProperty("grabber.web.magentatv.de").trim())));
        }

        if (props.getProperty("grabber.sample1") == null) {
            result.put("grabber.sample1", "false");
        } else {
            result.put("grabber.sample1", String.valueOf("enabled".equalsIgnoreCase(props.getProperty("grabber.sample1").trim())));
        }

        if (props.getProperty("grabber.debug") == null) {
            result.put("grabber.debug", "false");
        } else {
            result.put("grabber.debug", String.valueOf("enabled".equalsIgnoreCase(props.getProperty("grabber.debug").trim())));
        }

        result.put("eplist.waittime", String.valueOf(readWaitTime(props, "eplist.waittime", 7, 3)));

        result.put("grabber.web.magentatv.de.waittime", String.valueOf(readWaitTime(props, "grabber.web.magentatv.de.waittime", 24, 6)));

        result.put("grabber.sample1.waittime", String.valueOf(readWaitTime(props, "grabber.sample1.waittime", 24, 6)));

        return result;
    }
}

