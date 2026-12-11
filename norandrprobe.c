/* LD_PRELOAD shim for mpv on the kiosk (2026-11-02).
 * The Raspberry Pi Mesa patch "dri: check attached outputs and resolution to
 * decide max back buffers for vsync" (mesa 24.2.8 rpt1+) calls
 * xcb_randr_get_screen_resources on every frame.  That request forces Xorg to
 * re-read the monitor EDID over DDC (~55 ms) and dump all modelines into
 * Xorg.0.log (~4 GB/day).  Redirect it to the _current variant, which returns
 * the cached configuration.  The reply layout of both requests is identical.
 * Build: gcc -O2 -shared -fPIC -o norandrprobe.so norandrprobe.c -ldl
 */
#define _GNU_SOURCE
#include <dlfcn.h>
typedef struct { unsigned int sequence; } cookie_t;
cookie_t xcb_randr_get_screen_resources(void *conn, unsigned int window)
{
    static cookie_t (*current)(void *, unsigned int);
    if (!current)
        current = dlsym(RTLD_DEFAULT, "xcb_randr_get_screen_resources_current");
    return current(conn, window);
}
