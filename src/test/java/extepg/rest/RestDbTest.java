package extepg.rest;

import org.junit.jupiter.api.Test;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertSame;

class RestDbTest {

    @Test
    void removesNulCharacters() {
        String clean = "[{\"title\":\"Schätze\"}]";
        assertSame(clean, RestDb.withoutNul(clean));
        assertEquals("[{\"title\":\"Schätze\"}]", RestDb.withoutNul("[{\"title\":\"Sch\0ätze\0\"}]"));
        assertEquals("{\"d\":\"ab\"}", RestDb.withoutNul("{\"d\":\"a\\u0000b\"}"));
        // Backslash + Text "u0000" bleibt erhalten
        assertEquals("{\"d\":\"a\\\\u0000b\"}", RestDb.withoutNul("{\"d\":\"a\\\\u0000b\"}"));
        // Backslash und danach ein echtes \u0000
        assertEquals("{\"d\":\"a\\\\b\"}", RestDb.withoutNul("{\"d\":\"a\\\\\\u0000b\"}"));
        assertEquals(null, RestDb.withoutNul(null));
    }
}
