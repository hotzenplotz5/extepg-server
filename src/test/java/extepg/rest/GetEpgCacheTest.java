package extepg.rest;

import org.junit.jupiter.api.Test;

import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

class GetEpgCacheTest {

    @Test
    void acceptsGzip() {
        assertTrue(GetEpgCache.acceptsGzip("gzip"));
        assertTrue(GetEpgCache.acceptsGzip("deflate, gzip, br"));
        assertTrue(GetEpgCache.acceptsGzip("GZIP;q=0.5"));
        assertTrue(GetEpgCache.acceptsGzip("gzip; q=1"));
    }

    @Test
    void rejectsMissingOrDisabledGzip() {
        assertFalse(GetEpgCache.acceptsGzip(null));
        assertFalse(GetEpgCache.acceptsGzip(""));
        assertFalse(GetEpgCache.acceptsGzip("identity"));
        assertFalse(GetEpgCache.acceptsGzip("x-gzip2, br"));
        assertFalse(GetEpgCache.acceptsGzip("gzip;q=0"));
        assertFalse(GetEpgCache.acceptsGzip("gzip; q=0.000, identity"));
    }
}
