/*
 * Mac graphics driver hooks used by D3DMetal (part of the Apple Game Porting Toolkit)
 *
 * Copyright 2025 Brendan Shanks for CodeWeavers, Inc.
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2.1 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public
 * License along with this library; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA 02110-1301, USA
 */

#if defined(__x86_64__)

#include "config.h"

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

#include "macdrv_cocoa.h"
#import "cocoa_app.h"
#import "cocoa_event.h"
#import "cocoa_window.h"
#import "d3dmetal_objc.h"

#include <mach/mach_time.h>
#include <errno.h>
#include <math.h>
#include <time.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>

#pragma GCC diagnostic ignored "-Wdeclaration-after-statement"


/* WINEMAC_PACE_FPS=N: frame pacing for a game presenting through D3DMetal on a fixed
 * refresh rate display, for steady frames with low input latency.
 *
 * Steady frames on a fixed refresh need every frame shown for the same number of
 * refreshes (3 at 40 fps on 120 Hz). The game's own frame limiter keeps its own time,
 * not the display's, so now and then a frame finishes just after a refresh and stays on
 * screen a refresh longer (Black Myth: Wukong: 97% of frames on time, 72 ms from input
 * to screen). Presenting every 3rd refresh (D3D sync interval 3) gets every frame on
 * time but lets finished frames queue up for the display (166 ms). The engine's own way
 * out, starting each frame a set time before the refresh it's due at (Unreal's
 * r.GTSyncType=2), needs the times frames reached the screen, which D3DMetal doesn't
 * give (IDXGIOutput::GetFrameStatistics is unsupported).
 *
 * So it's done here: each drawable's presentedTime gives the refreshes frames hit, and
 * once a frame has been presented, the game's thread that owns the window is held when
 * it next pumps messages (macdrv_ProcessEvents for PeekMessage), i.e. before it reads
 * input for its next frame, until "lead" seconds before the refresh that next frame is
 * due at. D3DMetal's Present returns at once and its own thread asks for the drawable a
 * moment later (~0.05 ms), often after the game already pumps again: that pump waits up
 * to 1 ms for it. One hold per presented frame.
 * The lead follows how long frames take from there to the screen: a little shorter
 * after every frame on time, 4 ms longer after a late one, so about 1 frame in 200 is
 * late. The game should present with a sync interval of N refreshes (rhi.SyncInterval=3
 * in Unreal), so a frame done early still waits for its refresh, and start a frame only
 * after the previous one is presented (r.OneFrameThreadLag=0 r.GTSyncType=1 in Unreal).
 * WINEMAC_PACE_LOG=1 prints the pacing every 2 s.
 */
static struct
{
    pthread_mutex_t lock;
    double fps;             /* 0: off */
    double period;          /* the display's refresh period, s */
    int beats;              /* refreshes per frame */
    double lead;            /* s from letting a frame start to the refresh it's due at */
    uint64_t started;       /* id of the latest frame let start */
    uint64_t presenting;    /* id of the latest frame that asked for a drawable */
    uint64_t presents;      /* drawables asked for */
    uint64_t held_presents; /* presents when the latest frame was let start */
    pthread_cond_t presented;
    pthread_t thread;       /* the thread owning the game's window */
    int have_thread;
    double last_wake;
    uint64_t shown_id;      /* the latest frame on screen */
    double shown_time;
    double wake[64];        /* when frame id % 64 was let start */
    int log;
    double log_time, log_latency;
    unsigned int log_frames, log_late, log_slept, log_skipped;
} pacer = { .lock = PTHREAD_MUTEX_INITIALIZER, .presented = PTHREAD_COND_INITIALIZER };

static pthread_once_t pacer_once = PTHREAD_ONCE_INIT;
static const double pace_lead_down = 0.00002, pace_lead_up = 0.004, pace_lead_min = 0.004;

static double host_seconds(void)
{
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9;
}

/* WINEMAC_PACE_LOG=2: host time as Windows' QueryPerformanceCounter ms (Wine: mach_continuous_time) */
static double log_ms(double host)
{
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (host + ((double)mach_continuous_time() - (double)mach_absolute_time()) * tb.numer / tb.denom / 1e9) * 1000;
}

static void wait_until_host_seconds(double t)
{
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    mach_wait_until((uint64_t)(t * 1e9 * tb.denom / tb.numer));
}

static void pacer_init(void)
{
    const char *s = getenv("WINEMAC_PACE_FPS");
    pacer.fps = s ? strtod(s, NULL) : 0;
    if (!(pacer.fps >= 1 && pacer.fps <= 1000)) pacer.fps = 0;
    s = getenv("WINEMAC_PACE_LOG");
    pacer.log = s ? atoi(s) : 0;
    pacer.started = 1;
}

static BOOL pacer_enabled(void)
{
    pthread_once(&pacer_once, pacer_init);
    return pacer.fps > 0;
}

/* lock held */
static void pacer_set_beats(void)
{
    long beats = lround(1.0 / (pacer.period * pacer.fps));
    pacer.beats = beats < 1 ? 1 : beats;
}

/* The drawable a frame presents is being asked for: the id to follow it by. */
static uint64_t pacer_frame_presenting(CGDirectDisplayID display)
{
    uint64_t id;

    pthread_mutex_lock(&pacer.lock);
    if (!pacer.period || !(pacer.started & 255))
    {
        /* the nominal refresh; presentedTime refines it */
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
        double hz = mode ? CGDisplayModeGetRefreshRate(mode) : 0;
        if (mode) CGDisplayModeRelease(mode);
        if (hz < 1) hz = 60;
        if (!pacer.period || fabs(pacer.period * hz - 1) > 0.05)
        {
            pacer.period = 1 / hz;
            pacer_set_beats();
            if (!pacer.lead) pacer.lead = pacer.beats * pacer.period + 0.008;
        }
    }
    pacer.presenting = id = pacer.started;
    pacer.presents++;
    pthread_cond_broadcast(&pacer.presented);
    if (pacer.log == 2)
        fprintf(stderr, "winemac pace: %.3f drawable for %llu on thread %llu\n", log_ms(host_seconds()),
                (unsigned long long)id, (unsigned long long)pthread_mach_thread_np(pthread_self()));
    pthread_mutex_unlock(&pacer.lock);
    return id;
}

static void pacer_presented(uint64_t id, double t)
{
    pthread_mutex_lock(&pacer.lock);
    if (t > 0 && id > pacer.shown_id)
    {
        double frame = pacer.beats * pacer.period;

        if (pacer.shown_id)
        {
            double iv = t - pacer.shown_time;
            long k = lround(iv / pacer.period);

            if (k >= 1 && k <= 16 && fabs(iv - k * pacer.period) < 0.2 * pacer.period)
            {
                pacer.period += (iv / k - pacer.period) * 0.01;
                pacer_set_beats();
            }
            /* one frame after the other: late if it stayed a refresh longer */
            if (id - pacer.shown_id == 1)
            {
                if (iv > frame + 0.5 * pacer.period)
                {
                    pacer.lead = fmin(pacer.lead + pace_lead_up, 3 * frame);
                    pacer.log_late++;
                }
                else
                    pacer.lead = fmax(pacer.lead - pace_lead_down, pace_lead_min);
            }
        }
        if (pacer.wake[id % 64] > 0 && t > pacer.wake[id % 64])
        {
            pacer.log_latency += t - pacer.wake[id % 64];
            pacer.log_frames++;
        }
        if (pacer.log == 2)
            fprintf(stderr, "winemac pace: %.3f shown %llu at %.3f\n", log_ms(host_seconds()), (unsigned long long)id, log_ms(t));
        pacer.shown_id = id;
        pacer.shown_time = t;

        if (pacer.log && t - pacer.log_time >= 2)
        {
            if (pacer.log_time)
                fprintf(stderr, "winemac pace: %.0f fps on %.3f ms x%d, lead %.1f ms, %u frames shown, %u late, "
                        "start to screen %.1f ms, %u held, %u not\n", pacer.fps, pacer.period * 1000, pacer.beats,
                        pacer.lead * 1000, pacer.log_frames, pacer.log_late,
                        pacer.log_frames ? pacer.log_latency * 1000 / pacer.log_frames : 0,
                        pacer.log_slept, pacer.log_skipped);
            pacer.log_time = t;
            pacer.log_latency = 0;
            pacer.log_frames = pacer.log_late = pacer.log_slept = pacer.log_skipped = 0;
        }
    }
    pthread_mutex_unlock(&pacer.lock);
}

/* CLIENT_SURFACE_PRESENTED is handled on the thread owning the window: the one to hold */
void macdrv_pace_note_window_thread(void)
{
    if (!pacer_enabled() || pacer.have_thread) return;
    pthread_mutex_lock(&pacer.lock);
    pacer.thread = pthread_self();
    pacer.have_thread = 1;
    pthread_mutex_unlock(&pacer.lock);
}

/* The game's window thread pumps messages (PeekMessage and the like, before driver events
   are handled): if a frame was presented since the last hold, hold it until its next frame
   should start. */
void macdrv_pace_pump(void)
{
    double now, frame, wake = 0;
    uint64_t id;

    if (!pacer_enabled() || !pacer.have_thread || !pthread_equal(pacer.thread, pthread_self())) return;

    now = host_seconds();
    pthread_mutex_lock(&pacer.lock);
    frame = pacer.beats * pacer.period;
    if (pacer.presents == pacer.held_presents)
    {
        struct timespec deadline;
        int ret = 0;

        /* nothing presented yet: right after a hold, a pump within the frame; later, the
           frame's drawable may just not be asked for yet */
        if (!frame || now - pacer.last_wake < 0.25 * frame)
        {
            pthread_mutex_unlock(&pacer.lock);
            return;
        }
        clock_gettime(CLOCK_REALTIME, &deadline);
        deadline.tv_nsec += 1000000;
        if (deadline.tv_nsec >= 1000000000)
        {
            deadline.tv_sec++;
            deadline.tv_nsec -= 1000000000;
        }
        while (pacer.presents == pacer.held_presents && ret != ETIMEDOUT)
            ret = pthread_cond_timedwait(&pacer.presented, &pacer.lock, &deadline);
        if (pacer.presents == pacer.held_presents)
        {
            pthread_mutex_unlock(&pacer.lock);
            return;
        }
        now = host_seconds();
    }
    pacer.held_presents = pacer.presents;
    id = ++pacer.started;
    if (pacer.shown_id && id - pacer.shown_id <= 8 && now - pacer.shown_time < 0.5)
    {
        /* the refresh this frame is due at: after the frames presented before it, which
           may have queued up for the display (D3DMetal lets 4-5 do at first); waiting
           until then lets them go */
        wake = pacer.shown_time + (id - pacer.shown_id) * frame - pacer.lead;
        /* late already, or a schedule that doesn't fit: no wait */
        if (wake <= now || wake - now > 8 * frame) wake = 0;
    }
    if (wake) pacer.log_slept++;
    else pacer.log_skipped++;
    pthread_mutex_unlock(&pacer.lock);

    if (pacer.log == 2)
        fprintf(stderr, "winemac pace: %.3f start %llu, wait %.1f ms (shown %llu at %.3f)\n", log_ms(now),
                (unsigned long long)id, wake ? (wake - now) * 1000 : 0, (unsigned long long)pacer.shown_id,
                log_ms(pacer.shown_time));
    if (wake) wait_until_host_seconds(wake);

    pthread_mutex_lock(&pacer.lock);
    pacer.wake[id % 64] = pacer.last_wake = host_seconds();
    pthread_mutex_unlock(&pacer.lock);
}


@implementation WineMetalLayer

    /* WINEMAC_METAL_MAX_DRAWABLES=2: at most 2 drawables instead of CAMetalLayer's 3,
     * whatever D3DMetal asks for. A game whose frames are paced by the display (D3D's
     * sync interval) otherwise has up to 3 finished frames waiting to be shown, each
     * adding a frame to the input latency: Black Myth: Wukong at 40 fps on 120 Hz took
     * 166 ms from input to screen. With 2, one frame is on screen and the next is the
     * only one waiting; nextDrawable then blocks D3DMetal's present, and so the game,
     * until the frame on screen is replaced.
     */
    static NSUInteger forced_max_drawables(void)
    {
        static long value = -1;
        if (value < 0)
        {
            const char *s = getenv("WINEMAC_METAL_MAX_DRAWABLES");
            value = s ? strtol(s, NULL, 10) : 0;
            if (value != 2 && value != 3) value = 0;
        }
        return value;
    }

    - (instancetype) init
    {
        if ((self = [super init]) && forced_max_drawables())
            [super setMaximumDrawableCount:forced_max_drawables()];
        return self;
    }

    - (void) setMaximumDrawableCount:(NSUInteger)count
    {
        [super setMaximumDrawableCount:forced_max_drawables() ? forced_max_drawables() : count];
    }

    /* Extend [CAMetalLayer nextDrawable] so client_surface_present() can be
     * called for the corresponding client_surface.
     */
    - (id<CAMetalDrawable>) nextDrawable
    {
        /* WINEMAC_PACE_FPS: the frame's id, before the event below lets the next frame start
           (a game's fullscreen window is on the main display) */
        uint64_t pace_id = pacer_enabled() ? pacer_frame_presenting(CGMainDisplayID()) : 0;

        /* CAMetalLayer's delegate is the WineMetalView that contains it (seems like that's always true
         * for an NSView backing layer).
         * That WineMetalView's parent is the client_surface->cocoa_view WineContentView, it has the
         * client_surface set on it as an associated object.
         */
        if ([self.delegate isKindOfClass:NSClassFromString(@"WineMetalView")])
        {
            NSView* view = (NSView *)self.delegate;
            if ([view.superview isKindOfClass:NSClassFromString(@"WineContentView")] &&
                [view.window    isKindOfClass:NSClassFromString(@"WineWindow")])
            {
                void *client_surface = macdrv_get_view_d3dmetal_client_surface((macdrv_view)view.superview);
                if (client_surface)
                {
                    macdrv_event* event;
                    event = macdrv_create_event(CLIENT_SURFACE_PRESENTED, (WineWindow*)view.window);
                    event->client_surface_presented.client_surface = client_surface;

                    WineEventQueue *queue = [(WineWindow*)view.window queue];
                    [queue postEvent:event];
                    macdrv_release_event(event);
                }
            }
        }

        id<CAMetalDrawable> drawable = [super nextDrawable];
        if (pace_id && drawable)
            [drawable addPresentedHandler:^(id<MTLDrawable> shown) { pacer_presented(pace_id, shown.presentedTime); }];
        return drawable;
    }

@end

#endif
