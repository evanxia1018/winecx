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
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <objc/message.h>

#include "macdrv_cocoa.h"
#import "cocoa_app.h"
#import "cocoa_event.h"
#import "cocoa_window.h"
#import "d3dmetal_objc.h"

#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#pragma GCC diagnostic ignored "-Wdeclaration-after-statement"


/* WINEMAC_PACE_FPS=N: a frame limiter at the start of the game's frames, in step with the
 * display: N fps on a fixed refresh rate display with every frame on screen for the same
 * time and little input latency. For any game presenting through WineMetalLayer (D3DMetal,
 * DXMT) whose window thread pumps messages once per frame before reading input.
 *
 * Steady frames on a fixed refresh need each frame on screen for the same number of
 * refreshes (3 at 40 fps on 120 Hz). A limiter at present time (D3DMetal's D3DM_MAX_FPS, a
 * D3D sync interval of 3) gets that, but the game runs ahead until finished frames queue
 * up for the display, and every frame queued adds a frame of latency (Black Myth: Wukong:
 * 123 ms from input to screen with Unreal's own sync options; The Witcher 3: 137 ms). A
 * game's own limiter waits before the game reads input, so nothing queues, but it keeps
 * its own time, not the display's: now and then a frame finishes just after a refresh and
 * stays on screen a refresh longer (97% of frames on time).
 *
 * This limiter waits where a game's own does: the thread owning the game's window is held
 * when it first pumps messages (PeekMessage and the like, for input) in a frame, until
 * "lead" seconds before the refresh that frame is due at: the latest frame on screen (its
 * drawable's presentedTime) plus a frame time for every frame started since. Frames in
 * flight so push the start back, and nothing queues (Wukong 85-94 ms with 99.2-99.5% of
 * frames on time, The Witcher 3 55-69 ms with 99.7%). Frames are counted by those pumps,
 * the frames they show as by the drawables asked for: to line the two counts up, pacing
 * begins by holding the game until every frame presented so far is on screen (D3DMetal
 * queues up to 4 with its D3DM_MAX_FPS, asking for a frame's drawable only when it
 * presents it, up to 100 ms after the game's Present), and does that again whenever the
 * counts get out of step; a game that doesn't stop presenting meanwhile (a loading screen
 * drawn by another thread) isn't paced for 5 s. A frame still on its way between the
 * game's threads then shows as the drawable after the one counted: the counts are lined
 * up again by the time from a frame's start to its drawable (pacer_realign).
 *
 * A frame a refresh late that was held makes the lead 6 ms longer, a frame on time a
 * little shorter, so that WINEMAC_PACE_LATE percent of the frames held are late (default
 * 1; 0.3 for Wukong, which keeps its GPU 85% busy at 40 fps: 1 let 2% of the frames come
 * late, a few ms after their refresh). The rarest GPU spikes would need a frame or two
 * more latency for every frame; the lead is at most 3 frames, 75 ms. A frame late although
 * its GPU work was done a refresh earlier than frames on time need doesn't count: what
 * came after (macOS compositing it: a window, a screen recording, a 10-bit layer) made it
 * late, and a longer lead would only add latency. When late frames come in a run (2 in 8
 * frames: the GPU needs more than a frame's time for a while), the game isn't held until 8
 * frames in a row are on time again: holding it then only leaves the GPU idle between
 * frames and makes more of them late. Meanwhile frames queue up as without pacing, and the
 * first frames held after wait longer until the queue is gone. A frame done early waits
 * for its refresh in the translation layer's own limiter, set a little above N
 * (D3DM_MAX_FPS=45 for 40: no two frames less than 22 ms apart, so never two refreshes;
 * or a D3D sync interval of 3), with the game's own limiter off and VSync on.
 *
 * WINEMAC_PACE_QUEUE=K (without WINEMAC_PACE_FPS): no frame rate and no display deadline,
 * only no more than K frames in flight, as NVIDIA Reflex and DXGI's maximum frame latency
 * do on Windows. A game limited by its GPU otherwise runs its CPU side as far ahead as its
 * own queues let it: The Witcher 3 (D3DMetal, uncapped, ~20 ms of GPU work a frame)
 * started each frame with 4.4-4.8 frames between it and the screen, 28-47 ms from a
 * frame's start (input read) to its present and 11 ms more waiting behind the frame before
 * on the GPU, 63-81 ms from input to screen. D3DMetal has no frame latency setting and its
 * NVAPI stubs Reflex's sleep. So a frame's first pump (as above) waits until the GPU has
 * done frame id - K, counted the same way, and no longer than 1.5 GPU frames: with K = 2
 * the frame before keeps the GPU busy while this one is prepared (K = 1 would leave it
 * idle for the game's CPU side of each frame, 12.7 ms in The Witcher 3: ~30 fps). The
 * counts are lined up without draining (this frame shows as the next drawable) and counted
 * again when the GPU's queue at a frame's start shows they are a start off. Measured on the
 * MacBook's display at the user's saves, 3 runs each, input to screen and fps: The Witcher
 * 3 74-78 -> 53-60 ms (start to screen 63 -> 42 ms), 50-53 fps both; Black Myth: Wukong
 * 111-118 -> 94-95 ms, 44 fps both. The price is the queue that hid stalls of the game's
 * CPU side: Wukong's 70-120 ms streaming stalls now show (frames over 50 ms 1 in 8,500 ->
 * 1 in 2,400). A game that pumps twice a frame, more than 2 ms apart, would be counted
 * wrong all the time: check a game's log first. WINEMAC_PACE_LOG=1 prints the waits and
 * the time from start to screen every 2 s.
 *
 * WINEMAC_PACE_DRAIN=1 (with WINEMAC_PACE_QUEUE): the gate also works with frame generation
 * (DLSS-G through NVIDIA Streamline, which D3DMetal runs on MetalFX's frame interpolator).
 * Black Myth: Wukong's game thread, render thread and RHI thread each wait for Streamline's
 * presentation, so with frame generation a frame's GPU work starts about three frames after
 * its game thread started it (78 of the 102 ms from a frame's start to the screen, of which
 * the threads' own work is 19), and the gate never held: it counts frames by drawables, of
 * which there are two a frame (an interpolated one and the real one), and lines its counts
 * up by taking the frame that starts as the next one presented. So while MetalFX interpolates
 * frames, frames are counted by its interpolations (one a game frame), a frame's GPU work is
 * done when the command buffer with its interpolation is, and the counts are lined up by
 * draining as WINEMAC_PACE_FPS does, waiting 80 ms and more for any frame still between the
 * game's threads (with 1.5 GPU frames a drain could end before one, and the gate held no
 * frame). The checks of the GPU's queue, which can't see those frames, are off; a few waits
 * in a row that run out (the GPU's slow frames) don't drain again (a 100 ms hitch each); and
 * a pump soon after a frame's start isn't another start (Wukong at its own frame limit pumps
 * again 2.5 ms after some starts: counted, every frame waited for the one just before it,
 * 110 -> 35 fps). Without frame generation nothing changes. Measured with K = 2 at the user's
 * save (DLSS 540 + frame generation, 20 camera turns, input to screen): on a projector at 120
 * Hz (the game at 45-60 fps) 93 -> 78 ms over three runs each, 111 fps and the same frame
 * intervals; on the MacBook's display (40 fps, before the last two fixes) 119 -> 104 ms, 80 ->
 * 78 fps. Without frame generation 65 ms both. Wukong shows a camera turn a game frame after
 * the one that read the input, with frame generation or without.
 *
 * WINEMAC_PACE_LOG=1 prints the pacing every 2 s, 2 also every frame (pump, start,
 * present, gpu done, shown), 3 every pump with its flags; WINEMAC_PACE_DRY=1 measures and
 * logs without holding the game; WINEMAC_PACE_SPIN=1 spins instead of sleeping in the hold.
 */
static struct
{
    pthread_mutex_t lock;
    pthread_cond_t gpu_cond;    /* signalled when a frame's GPU work is done */
    double fps;                 /* 0: off */
    int queue;                  /* WINEMAC_PACE_QUEUE: frames in flight, 0: off */
    int drain;                  /* WINEMAC_PACE_DRAIN: line the counts up by draining, as WINEMAC_PACE_FPS does */
    int dry, log, spin;
    double period;              /* the display's refresh period, s */
    int beats;                  /* refreshes per frame */
    double lead;                /* s from letting a frame start to the refresh it's due at */
    double lead_down;           /* s the lead gets shorter by after a frame on time */
    double lead_down_steady;    /* that once frames have been late (WINEMAC_PACE_LATE) */
    uint64_t late_ids[2];       /* the latest two late frames */
    uint64_t presents;          /* drawables asked for: the id of the frame each shows */
    uint64_t starts;            /* frames started (first pumps): the id a frame will show as */
    uint64_t retired;           /* drawables shown or dropped */
    double presented_at;        /* when the latest drawable was asked for */
    int in_step;                /* starts and presents counted alike since the latest drain */
    uint64_t first_id;          /* the first frame after a drain: not late or on time */
    double paused_until;        /* no pacing until then (a drain that didn't empty) */
    uint64_t shown_id;          /* the latest frame on screen */
    double shown_time;
    double released;            /* when the latest frame was let start */
    double start_iv;            /* average time between frame starts, s */
    double release[64];         /* when frame id % 64 was let start */
    double presented[64];       /* when frame id % 64 asked for its drawable */
    double gpu_done[64];        /* when frame gpu_done_id[id % 64]'s GPU work was done */
    uint64_t gpu_done_id[64];
    uint64_t gpu_done_max;      /* the latest frame whose GPU work is done */
    double gpu_done_time;       /* when */
    double gpu_frame;           /* average time between frames' GPU work done, s */
    int fg;                     /* WINEMAC_PACE_QUEUE: frames counted by frame interpolations, not drawables */
    uint64_t interps;           /* frame interpolations encoded: with frame generation, game frames sent */
    double interp_at;           /* when the latest was */
    uint64_t interps_done;      /* the latest interpolation whose GPU work is done */
    double interp_done_time;    /* when */
    double interp_frame;        /* average time between interpolations' GPU work done, s */
    struct { void *cb; uint64_t frame; } interp_cbs[8];  /* Metal 4 command buffers with an interpolation, not committed */
    int interp_cbs_used;
    uint64_t fg_shown;          /* with frame generation: the latest frame on screen (as tagged by its drawables) */
    int queue_timeouts;         /* frames in a row that waited for the GPU as long as allowed */
    int run_ahead, run_behind;  /* WINEMAC_PACE_QUEUE: starts in a row that look counted one ahead / behind */
    double slack[128];          /* from GPU work done to refresh, of the latest frames on time */
    unsigned int slacks;
    uint64_t held_id;           /* the frame being held, 0 if none */
    char was_held[64];          /* whether frame id % 64 was held */
    int unpaced;                /* frames on time still needed before holding again */
    double pumped;              /* the window thread's latest pump */
    pthread_t thread;           /* the thread owning the game's window */
    int have_thread;
    double log_time, log_latency, log_wait, log_ahead, log_drain_time;
    unsigned int log_frames, log_late, log_late_held, log_late_shown, log_held, log_free, log_drains, log_realigned;
    unsigned int log_timeouts;
} pacer = { .lock = PTHREAD_MUTEX_INITIALIZER, .gpu_cond = PTHREAD_COND_INITIALIZER };

static pthread_once_t pacer_once = PTHREAD_ONCE_INIT;

/* the longest lead: 3 frames, at least 75 ms (The Witcher 3 at 60 fps in a window, its frames
   counted one off: 63-72 ms; more lets the lead grow while the screen is recorded, which has
   macOS composite every frame and frames need more time to the screen) */
static double pacer_max_lead(double frame)
{
    return fmax(3 * frame, 0.075);
}
static const double pace_lead_up = 0.006, pace_lead_down_start = 0.0001;

static double host_seconds(void)
{
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9;
}

/* host time as Windows' QueryPerformanceCounter ms (Wine: mach_continuous_time), for logs */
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
    double late;
    const char *s = getenv("WINEMAC_PACE_FPS");
    pacer.fps = s ? strtod(s, NULL) : 0;
    if (!(pacer.fps >= 1 && pacer.fps <= 1000)) pacer.fps = 0;
    s = getenv("WINEMAC_PACE_QUEUE");
    pacer.queue = s && !pacer.fps ? atoi(s) : 0;
    if (pacer.queue < 1 || pacer.queue > 4) pacer.queue = 0;
    s = getenv("WINEMAC_PACE_DRAIN");
    pacer.drain = pacer.queue && s && atoi(s) == 1;
    s = getenv("WINEMAC_PACE_LOG");
    pacer.log = s ? atoi(s) : 0;
    s = getenv("WINEMAC_PACE_DRY");
    pacer.dry = s && s[0] == '1';
    s = getenv("WINEMAC_PACE_SPIN");
    pacer.spin = s && s[0] == '1';
    s = getenv("WINEMAC_PACE_LATE");
    late = s ? strtod(s, NULL) / 100 : 0.01;
    if (!(late > 0.0005 && late < 0.2)) late = 0.01;
    pacer.lead_down_steady = pace_lead_up * late / (1 - late);
    pacer.lead_down = fmax(pace_lead_down_start, pacer.lead_down_steady);
}

static BOOL pacer_enabled(void)
{
    pthread_once(&pacer_once, pacer_init);
    return pacer.fps > 0 || pacer.queue > 0;
}

/* lock held */
static void pacer_set_beats(void)
{
    long beats = pacer.fps ? lround(1.0 / (pacer.period * pacer.fps)) : 1;
    pacer.beats = beats < 1 ? 1 : beats;
}

/* lock held: frame start id + by (1 or -1) shows as drawable id: number the starts as
   their drawables */
static void pacer_recount(int by)
{
    int i;

    if (by > 0)
        for (i = 0; i < 63; i++)
        {
            uint64_t k = pacer.starts - 63 + i;
            pacer.release[k % 64] = pacer.release[(k + 1) % 64];
            pacer.was_held[k % 64] = pacer.was_held[(k + 1) % 64];
        }
    else
        for (i = 0; i < 63; i++)
        {
            uint64_t k = pacer.starts + 1 - i;
            pacer.release[k % 64] = pacer.release[(k - 1) % 64];
            pacer.was_held[k % 64] = pacer.was_held[(k - 1) % 64];
        }
    pacer.starts -= by;
    if (pacer.held_id) pacer.held_id -= by;
    pacer.log_realigned++;
}

/* lock held. Frames are counted twice, by their starts and by their drawables, and the
   counts are lined up when pacing begins: every frame presented is on screen, so the next
   to start shows as the next drawable. But a frame can still be on its way then, between
   the game's threads, and come after (Black Myth: Wukong, after a hold: its render thread
   presented the frame before only once the game thread went on): then every frame shows
   as the drawable after the one counted, and is due a frame later than paced for. A
   frame's drawable comes a steady time after its start (Wukong 11 ms; never before it),
   so the count it shows as is the one that makes that time shortest but not negative, if
   that is clearly less than a frame: checked over the latest 12 frames held on every
   drawable, the starts are counted again. */
static void pacer_realign(uint64_t id)
{
    static const int n = 12;
    int best = 0, off, i, j;
    double med[3], frame = pacer.beats * pacer.period;

    if (!pacer.fps || !pacer.in_step || pacer.unpaced || id < pacer.first_id + n + 2 || pacer.starts < id) return;
    /* only while frames are held: frames let run start as soon as the one before is done,
       and a drawable can come after the next frame's start */
    for (i = 0; i < n; i++) if (!pacer.was_held[(pacer.starts - i) % 64]) return;
    for (off = -1; off <= 1; off++)
    {
        double d[12];
        int valid = 0;
        for (i = 0; i < n; i++)
        {
            uint64_t k = id - 1 - i;
            double v = pacer.presented[k % 64] - pacer.release[(k + off) % 64];
            if (k + off < pacer.first_id || k + off > pacer.starts || !(v > 0.001 && v < 0.2)) continue;
            d[valid++] = v;
        }
        if (valid < n * 3 / 4) { med[off + 1] = -1; continue; }
        for (i = 1; i < valid; i++)
            for (j = i; j > 0 && d[j - 1] > d[j]; j--) { double t = d[j]; d[j] = d[j - 1]; d[j - 1] = t; }
        med[off + 1] = d[valid / 2];
    }
    best = med[1] > 0 ? 0 : 2;
    for (off = -1; off <= 1; off++)
        if (med[off + 1] > 0 && (best == 2 || med[off + 1] < med[best + 1])) best = off;
    if (best == 2 || !best || med[best + 1] > 0.6 * frame || (med[1] > 0 && med[1] - med[best + 1] < 0.4 * frame)) return;

    pacer_recount(best);
    pacer.lead = fmin(fmax(pacer.lead - best * frame, -3 * frame), pacer_max_lead(frame));
    if (pacer.log >= 2)
        fprintf(stderr, "winemac pace: frame starts recounted by %d (start to drawable %.1f / %.1f / %.1f ms)\n",
                -best, med[0] * 1000, med[1] * 1000, med[2] * 1000);
}

/* lock held. WINEMAC_PACE_QUEUE: the frame whose GPU work frame id waits for, K before it.
   Also when that frame isn't presented yet (the game's CPU side is late with it): then the
   hold times out. Not holding a frame start then let The Witcher 3's main thread pump again
   while it waited for its render thread, every 5 ms, and each pump counted as a frame start
   ran the counts further ahead (19% of frames over 25 ms). */
static uint64_t queue_need(uint64_t id)
{
    return id > (uint64_t)pacer.queue ? id - pacer.queue : 0;
}

/* lock held. WINEMAC_PACE_QUEUE's frames sent to the GPU and done there: drawables, or with
   frame generation interpolations */
static uint64_t queue_sent(void)
{
    return pacer.fg ? pacer.interps : pacer.presents;
}

static uint64_t queue_done(void)
{
    return pacer.fg ? pacer.interps_done : pacer.gpu_done_max;
}

/* lock held: WINEMAC_PACE_DRAIN applies (with frame generation only: without it the frame that starts
   is the next presented, and the checks of the GPU's queue line the counts up again) */
static BOOL queue_drains(void)
{
    return pacer.drain && pacer.fg;
}

/* A drawable is being asked for: a frame is being presented. Returns its id; *frame: with
   frame generation the game frame it shows, the latest whose GPU work is done (Streamline's
   present thread asks for a frame's drawables once it is) */
static uint64_t pacer_frame_presenting(uint64_t *frame)
{
    double now = host_seconds();
    uint64_t id;

    pthread_mutex_lock(&pacer.lock);
    if (!pacer.period || !(pacer.presents & 255))
    {
        /* the main display's nominal refresh (a game's full screen window is there);
           the times frames reach the screen refine it */
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(CGMainDisplayID());
        double hz = mode ? CGDisplayModeGetRefreshRate(mode) : 0;
        if (mode) CGDisplayModeRelease(mode);
        if (hz < 1) hz = 60;
        if (!pacer.period || fabs(pacer.period * hz - 1) > 0.05)
        {
            pacer.period = 1 / hz;
            pacer_set_beats();
            if (!pacer.lead) pacer.lead = 2 * pacer.beats * pacer.period;
        }
    }
    id = ++pacer.presents;
    pacer.presented_at = now;
    pacer.presented[id % 64] = now;
    *frame = pacer.fg ? pacer.interps_done : 0;
    pacer_realign(id);
    pthread_mutex_unlock(&pacer.lock);
    if (pacer.log >= 2 && *frame)
        fprintf(stderr, "winemac pace: %.3f present %llu, frame %llu\n", log_ms(now), (unsigned long long)id,
                (unsigned long long)*frame);
    else if (pacer.log >= 2)
        fprintf(stderr, "winemac pace: %.3f present %llu\n", log_ms(now), (unsigned long long)id);
    return id;
}

/* lock held: the least time from GPU work done to refresh that frames need to be on time, as
   the 5th percentile of the latest 128 frames on time's */
static double pacer_needed_slack(void)
{
    double d[128];
    unsigned int n = pacer.slacks < 128 ? pacer.slacks : 128, i, j;
    for (i = 0; i < n; i++)
    {
        d[i] = pacer.slack[i];
        for (j = i; j > 0 && d[j - 1] > d[j]; j--) { double t = d[j]; d[j] = d[j - 1]; d[j - 1] = t; }
    }
    return d[n / 20];
}

/* Frame id reached the screen at t (presentedTime; 0 if it never did); with frame generation
   it shows game frame frame. */
static void pacer_presented(uint64_t id, uint64_t frame, double t)
{
    pthread_mutex_lock(&pacer.lock);
    pacer.retired++;
    /* with frame generation, start to screen is to the first drawable of a game frame (the
       interpolated one, half way there) */
    if (t > 0 && pacer.fg && frame > pacer.fg_shown)
    {
        if (pacer.release[frame % 64] > 0 && t > pacer.release[frame % 64] && t - pacer.release[frame % 64] < 0.5)
        {
            pacer.log_latency += t - pacer.release[frame % 64];
            pacer.log_frames++;
        }
        pacer.fg_shown = frame;
    }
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
                frame = pacer.beats * pacer.period;
            }
            /* one frame after the other: late if it stayed a refresh longer */
            if (pacer.fps && id == pacer.shown_id + 1 && id != pacer.first_id)
            {
                double done = pacer.gpu_done_id[id % 64] == id ? pacer.gpu_done[id % 64] : 0;
                /* time from its GPU work done to its refresh */
                double slack = done > 0 && t - done < 0.5 ? pacer.shown_time + frame - done : -1;
                BOOL late = iv > frame + 0.5 * pacer.period;

                if (!late && slack >= 0) pacer.slack[pacer.slacks++ % 128] = slack;
                /* late although its GPU work was done a refresh earlier than frames on time need:
                   what comes after was late (the compositor: Black Myth: Wukong, The Witcher 3
                   in a window), not the frame's start, and a longer lead only adds latency */
                if (late && slack >= 0 && pacer.slacks >= 40 && slack >= pacer_needed_slack() + pacer.period)
                {
                    pacer.log_late++;
                    pacer.log_late_shown++;
                }
                else if (late)
                {
                    if (pacer.was_held[id % 64] && !pacer.unpaced)
                    {
                        pacer.lead = fmin(pacer.lead + pace_lead_up, pacer_max_lead(frame));
                        pacer.lead_down = pacer.lead_down_steady;
                        pacer.log_late_held++;
                    }
                    /* a run of late frames */
                    if (pacer.late_ids[0] && id - pacer.late_ids[0] <= 8) pacer.unpaced = 8;
                    pacer.late_ids[1] = pacer.late_ids[0];
                    pacer.late_ids[0] = id;
                    pacer.log_late++;
                }
                else if (pacer.unpaced)
                    pacer.unpaced--;
                else
                    pacer.lead = fmax(pacer.lead - pacer.lead_down, -3 * frame);
            }
        }
        if (!pacer.fg && pacer.release[id % 64] > 0 && t > pacer.release[id % 64] && t - pacer.release[id % 64] < 0.5)
        {
            pacer.log_latency += t - pacer.release[id % 64];
            pacer.log_frames++;
        }
        if (pacer.log >= 2)
            fprintf(stderr, "winemac pace: %.3f shown %llu\n", log_ms(t), (unsigned long long)id);
        pacer.shown_id = id;
        pacer.shown_time = t;

        if (pacer.log && t - pacer.log_time >= 2)
        {
            if (pacer.log_time && pacer.queue)
                fprintf(stderr, "winemac pace: queue %d%s%s, GPU frame %.1f ms, %u held (%.1f ms), %u not, %u timed out, "
                        "%.2f frames ahead of the screen at start, start to screen %.1f ms, %u drains (%.0f ms)\n",
                        pacer.queue, pacer.dry ? " (dry run)" : "",
                        pacer.fg ? " (frame generation: frames counted by interpolations)" : "",
                        (pacer.fg ? pacer.interp_frame : pacer.gpu_frame) * 1000, pacer.log_held,
                        pacer.log_held ? pacer.log_wait * 1000 / pacer.log_held : 0, pacer.log_free, pacer.log_timeouts,
                        pacer.log_held + pacer.log_free ? pacer.log_ahead / (pacer.log_held + pacer.log_free) : 0,
                        pacer.log_frames ? pacer.log_latency * 1000 / pacer.log_frames : 0, pacer.log_drains,
                        pacer.log_drain_time * 1000);
            else if (pacer.log_time)
                fprintf(stderr, "winemac pace: %.0f fps on %.3f ms x%d%s, lead %.1f ms, %u late (%u held, %u after the GPU), %u held (%.1f ms), "
                        "%u not, %.2f frames ahead of the screen at start, start to screen %.1f ms, %u drains (%.0f ms), %u recounts\n",
                        pacer.fps, pacer.period * 1000, pacer.beats, pacer.dry ? " (dry run)" : "", pacer.lead * 1000,
                        pacer.log_late, pacer.log_late_held, pacer.log_late_shown, pacer.log_held, pacer.log_held ? pacer.log_wait * 1000 / pacer.log_held : 0,
                        pacer.log_free, pacer.log_held + pacer.log_free ? pacer.log_ahead / (pacer.log_held + pacer.log_free) : 0,
                        pacer.log_frames ? pacer.log_latency * 1000 / pacer.log_frames : 0, pacer.log_drains,
                        pacer.log_drain_time * 1000, pacer.log_realigned);
            pacer.log_time = t;
            pacer.log_latency = pacer.log_wait = pacer.log_ahead = pacer.log_drain_time = 0;
            pacer.log_frames = pacer.log_late = pacer.log_late_held = pacer.log_held = pacer.log_free = pacer.log_drains = 0;
            pacer.log_realigned = pacer.log_late_shown = pacer.log_timeouts = 0;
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

/* The window thread pumps messages (PeekMessage flags), before the driver's events are
   handled. Its first pump in a frame starts the next frame: hold it until then. A pump for
   other messages than input doesn't start a frame: Unreal Engine's game thread peeks with
   PM_NOREMOVE | PM_QS_SENDMESSAGE about every millisecond while it waits for its render
   thread (Black Myth: Wukong); counted as a frame, it was held mid-frame and the counts got
   out of step: 4% of its frames came late. */
void macdrv_pace_pump(unsigned int flags)
{
    static const unsigned int qs_input = 0x0001 /* QS_KEY */ | 0x0002 /* QS_MOUSEMOVE */ |
                                         0x0004 /* QS_MOUSEBUTTON */ | 0x0400 /* QS_RAWINPUT */;
    double now, frame, due = 0, wake = 0, wait, gap;
    uint64_t id;

    if (!pacer_enabled() || !pacer.have_thread || !pthread_equal(pacer.thread, pthread_self())) return;
    if ((flags >> 16) && !((flags >> 16) & qs_input))
    {
        if (pacer.log >= 3) fprintf(stderr, "winemac pace: %.3f pump %#x, not input\n", log_ms(host_seconds()), flags);
        return;
    }

    now = host_seconds();
    gap = now - pacer.pumped;
    pacer.pumped = now;
    if (pacer.log >= 3 || (pacer.log >= 2 && gap > 0.0005))
        fprintf(stderr, "winemac pace: %.3f pump %#x\n", log_ms(now), flags);

    pthread_mutex_lock(&pacer.lock);
    frame = pacer.beats * pacer.period;
    /* not a frame's first pump: one right after another (a pump handling its messages) */
    if (!frame || gap < 0.002 || now < pacer.paused_until)
    {
        pthread_mutex_unlock(&pacer.lock);
        return;
    }
    /* WINEMAC_PACE_DRAIN: nor one soon after the frame's start (Black Myth: Wukong at its own frame limit
       pumps again 2.5 ms after some starts: counted, every later frame waited for the one just before it) */
    if (queue_drains() && pacer.in_step && pacer.start_iv > 0 && now - pacer.released < 0.4 * pacer.start_iv)
    {
        pthread_mutex_unlock(&pacer.lock);
        if (pacer.log >= 2) fprintf(stderr, "winemac pace: %.3f pump %.1f ms after the start, not a frame\n",
                                    log_ms(now), (now - pacer.released) * 1000);
        return;
    }
    /* WINEMAC_PACE_DRAIN: frame generation on (an interpolation in the latest 0.25 s, and the
       GPU seen to finish them) or off: count the frames the other way from now on */
    if (pacer.queue && pacer.drain)
    {
        int fg = pacer.interps && now - pacer.interp_at < 0.25 && now - pacer.interp_done_time < 0.5;
        if (fg != pacer.fg)
        {
            pacer.fg = fg;
            pacer.in_step = 0;
            pacer.queue_timeouts = 0;
            if (pacer.log) fprintf(stderr, "winemac pace: frame generation %s: frames counted by %s\n",
                                   fg ? "on" : "off", fg ? "interpolations" : "drawables");
        }
    }
    if (pacer.in_step)
    {
        uint64_t sent = pacer.queue ? queue_sent() : pacer.presents;
        double iv = now - pacer.released;

        if (iv > 0.004 && iv < 0.2) pacer.start_iv = pacer.start_iv ? pacer.start_iv + (iv - pacer.start_iv) * 0.1 : iv;
        id = ++pacer.starts;
        /* the frame just started shows as id: by now the game presented the frame before
           it, or one or two before that (presented once the next started; asked for a bit
           after Present) - else counts are out of step (a frame without a pump, a pump
           that isn't a frame) */
        if (sent >= id || sent + 4 < id) pacer.in_step = 0;
        /* WINEMAC_PACE_DRAIN: frames of the game's own pipeline between its start and its present may be
           up to K and the frame waited for */
        if (queue_drains()) pacer.in_step = !(sent >= id || sent + pacer.queue + 3 < id);
    }
    if (!pacer.in_step && pacer.queue && !queue_drains())
    {
        /* WINEMAC_PACE_QUEUE: no drain (holding the game up to 0.5 s each time, over and
           over in The Witcher 3's menus at 130 fps, where a frame's drawable comes after the
           next frame starts): this frame shows as the next drawable. If one is still on its
           way, or a start is counted that wasn't one, the GPU's queue below tells */
        id = pacer.starts = queue_sent() + 1;
        pacer.first_id = id;
        pacer.in_step = 1;
        pacer.run_ahead = pacer.run_behind = 0;
        pacer.log_drains++;
    }
    if (!pacer.in_step)
    {
        double start = now;
        BOOL empty;

        if (!pacer.dry)
        {
            /* until every frame presented is on screen and none came for 2 frames (WINEMAC_PACE_DRAIN:
               and every frame interpolated is done, none for 1.5 GPU frames: a game's frames can be two
               or three between its threads before the first is presented) */
            double quiet = 2 * frame, g = pacer.fg ? pacer.interp_frame : pacer.gpu_frame;
            /* a frame still between the game's threads comes out up to a whole frame's way later (Black Myth:
               Wukong with frame generation: 50-60 ms from its start to its interpolation; with 1.5 GPU frames
               a drain could end before it, and the gate then never held) */
            if (queue_drains()) quiet = fmax(quiet, fmax(0.08, 3 * (g > 0 && g < 0.1 ? g : 0.03)));
            while (!(empty = pacer.presents == pacer.retired && now - pacer.presented_at > quiet &&
                             (!pacer.fg || (pacer.interps == pacer.interps_done && now - pacer.interp_at > quiet))) &&
                   now - start < 0.5)
            {
                pthread_mutex_unlock(&pacer.lock);
                macdrv_pace_process_sent();
                usleep(500);
                pthread_mutex_lock(&pacer.lock);
                now = host_seconds();
            }
            pacer.log_drains++;
            pacer.log_drain_time += now - start;
            if (!empty)
            {
                pacer.paused_until = now + 5;
                pthread_mutex_unlock(&pacer.lock);
                if (pacer.log) fprintf(stderr, "winemac pace: frames keep coming, not pacing for 5 s\n");
                return;
            }
        }
        id = pacer.starts = (pacer.queue ? queue_sent() : pacer.presents) + 1;
        pacer.first_id = id;
        pacer.was_held[id % 64] = 1;
        pacer.queue_timeouts = 0;
        pacer.in_step = 1;
        pacer.released = pacer.pumped = pacer.release[id % 64] = now;
        pthread_mutex_unlock(&pacer.lock);
        if (pacer.log >= 2)
            fprintf(stderr, "winemac pace: %.3f start %llu after %.1f ms draining\n", log_ms(now),
                    (unsigned long long)id, (now - start) * 1000);
        return;
    }
    if (pacer.queue)
    {
        /* WINEMAC_PACE_QUEUE: until frame id - K's GPU work is done, while frames' GPU work is
           seen to be done (and for 1.5 GPU frames at most); handle sent messages meanwhile, as
           below. Four waits in a row that ran out: the counts may be out of step, line them up
           again */
        uint64_t need = queue_need(id), shown = pacer.fg ? pacer.fg_shown : pacer.shown_id;
        double gpu_frame = pacer.fg ? pacer.interp_frame : pacer.gpu_frame;
        double limit = now + fmin(fmax(1.5 * gpu_frame, 0.004), 0.1), started = now;
        BOOL gate = !pacer.dry && queue_done() && now - (pacer.fg ? pacer.interp_done_time : pacer.gpu_done_time) < 0.5;
        BOOL timed_out = FALSE;

        if (shown && id > shown) pacer.log_ahead += id - shown;
        pacer.held_id = id;
        pacer.was_held[id % 64] = gate && queue_done() < need;
        while (gate && queue_done() < (need = queue_need(pacer.held_id)))
        {
            struct timespec ts = { 0, 0 };

            if ((now = host_seconds()) >= limit)
            {
                timed_out = TRUE;
                break;
            }
            ts.tv_nsec = (long)(fmin(limit - now, 0.0005) * 1e9);
            pthread_cond_timedwait_relative_np(&pacer.gpu_cond, &pacer.lock, &ts);
            pthread_mutex_unlock(&pacer.lock);
            macdrv_pace_process_sent();
            pthread_mutex_lock(&pacer.lock);
        }
        now = host_seconds();
        if (pacer.was_held[pacer.held_id % 64]) pacer.log_held++;
        else pacer.log_free++;
        pacer.log_wait += now - started;
        if (timed_out)
        {
            pacer.log_timeouts++;
            /* WINEMAC_PACE_DRAIN: a few waits in a row that run out are the GPU's slow frames, not counts out
               of step (each drain is a 100 ms hitch): only twelve */
            if (++pacer.queue_timeouts >= (queue_drains() ? 12 : 4))
            {
                pacer.in_step = 0;
                pacer.queue_timeouts = 0;
            }
        }
        else pacer.queue_timeouts = 0;
        /* The GPU's queue when this frame starts: presented frames whose GPU work isn't done.
           Counted right it is K - 1 (with K = 2 the GPU works on the frame before while this
           one is prepared). 0 twice in a row after waiting: frames are counted a start ahead
           (a start was counted that wasn't a frame: The Witcher 3's main thread pumps while it
           waits for its render thread, which stalled for 60 ms), each frame waits for the one
           just before it, and the GPU idles in between: 30 ms frames instead of 20 (at first
           the GPU even clocked down, to 14 fps). K or more four times in a row without a time
           out: counted a start behind (Black Myth: Wukong after a 118 ms stall of its own),
           and frames aren't held at all. Count the starts again. Waits that time out don't
           count: the frame waited for was late on the CPU side (a stall). */
        {
            uint64_t q = queue_sent() - queue_done();
            BOOL held = pacer.was_held[pacer.held_id % 64];

            /* not with WINEMAC_PACE_DRAIN: frames still between the game's threads aren't in the GPU's queue */
            pacer.run_ahead = !queue_drains() && held && !timed_out && !q ? pacer.run_ahead + 1 : 0;
            pacer.run_behind = !queue_drains() && gate && !timed_out && q >= (uint64_t)pacer.queue ? pacer.run_behind + 1 : 0;
            if (pacer.run_ahead >= 2 || pacer.run_behind >= 4)
            {
                int by = pacer.run_ahead >= 2 ? 1 : -1;
                pacer_recount(by);
                pacer.run_ahead = pacer.run_behind = 0;
                if (pacer.log) fprintf(stderr, "winemac pace: frame starts recounted by %d (gpu queue %llu)\n",
                                       -by, (unsigned long long)q);
            }
        }
        pacer.released = pacer.pumped = pacer.release[pacer.held_id % 64] = now;
        id = pacer.held_id;
        pacer.held_id = 0;
        pthread_mutex_unlock(&pacer.lock);
        if (pacer.log >= 2)
            fprintf(stderr, "winemac pace: %.3f start %llu, waited %.2f ms for gpu done %llu%s\n", log_ms(now),
                    (unsigned long long)id, (now - started) * 1000, (unsigned long long)need,
                    timed_out ? ", timed out" : "");
        return;
    }
    if (pacer.shown_id && now - pacer.shown_time < 0.5 && id > pacer.shown_id && !pacer.unpaced)
    {
        due = pacer.shown_time + (id - pacer.shown_id) * frame;
        wake = fmin(due - pacer.lead, now + 1.5 * frame);
        if (wake <= now) wake = 0;
        pacer.log_ahead += id - pacer.shown_id;
    }
    wait = wake ? wake - now : 0;
    pacer.was_held[id % 64] = wake && !pacer.dry;
    pacer.held_id = id;
    if (wake) pacer.log_held++;
    else pacer.log_free++;
    pacer.log_wait += wait;
    if (pacer.dry) wake = 0;
    pthread_mutex_unlock(&pacer.lock);

    if (pacer.log >= 2)
        fprintf(stderr, "winemac pace: %.3f start %llu, due %.3f, wait %.2f ms\n", log_ms(now),
                (unsigned long long)id, due ? log_ms(due) : 0, wait * 1000);
    /* Holding the thread, handle the messages other threads send to its windows meanwhile, every
       0.5 ms: a D3D swap chain's Present sends some to the game's window and waits until they are
       handled (Black Myth: Wukong's render thread did, on every frame); else the frame before
       the one held waits for the hold to end before it is presented, and comes late. */
    while (wake && (now = host_seconds()) < wake)
    {
        macdrv_pace_process_sent();
        if (!pacer.spin) wait_until_host_seconds(fmin(wake, now + 0.0005));
    }

    pthread_mutex_lock(&pacer.lock);
    /* the pumps right after the hold are the same frame's (renumbered if recounted meanwhile) */
    pacer.released = pacer.pumped = pacer.release[pacer.held_id % 64] = host_seconds();
    pacer.held_id = 0;
    pthread_mutex_unlock(&pacer.lock);
}


/* WINEMAC_LOG_SCALER=1 prints, every 2 s, the sizes D3DMetal gives MetalFX's upscaler for
 * DLSS (and the sizes in its own descriptors) and how many frames MetalFX upscaled, to
 * check what a game's dynamic resolution does.
 */
static const char *scaler_sels[] =
{
    "setInputContentWidth:", "setInputContentHeight:", "setContentWidth:", "setContentHeight:",
    "setInputWidth:", "setInputHeight:", "setOutputWidth:", "setOutputHeight:", "encodeToCommandBuffer:",
};
#define SCALER_SELS (sizeof(scaler_sels) / sizeof(scaler_sels[0]))

static struct
{
    pthread_mutex_t lock;
    int enabled, scans, frames;
    Method hooked[256];
    unsigned int nhooked;
    struct { unsigned int n; NSUInteger min, max; double sum; } stat[SCALER_SELS];
    double since;
} scaler_log = { PTHREAD_MUTEX_INITIALIZER, -1 };

static void scaler_note(unsigned int sel, NSUInteger value)
{
    double now = host_seconds();
    unsigned int i;

    pthread_mutex_lock(&scaler_log.lock);
    if (!scaler_log.stat[sel].n++) scaler_log.stat[sel].min = scaler_log.stat[sel].max = value;
    if (value < scaler_log.stat[sel].min) scaler_log.stat[sel].min = value;
    if (value > scaler_log.stat[sel].max) scaler_log.stat[sel].max = value;
    scaler_log.stat[sel].sum += value;
    if (now - scaler_log.since >= 2)
    {
        fprintf(stderr, "winemac scaler: %.3f", log_ms(now));
        for (i = 0; i < SCALER_SELS; i++)
        {
            if (!scaler_log.stat[i].n) continue;
            if (i == SCALER_SELS - 1)
                fprintf(stderr, ", %s x%u", scaler_sels[i], scaler_log.stat[i].n);
            else
                fprintf(stderr, ", %s x%u %lu..%lu mean %.0f", scaler_sels[i], scaler_log.stat[i].n,
                        (unsigned long)scaler_log.stat[i].min, (unsigned long)scaler_log.stat[i].max,
                        scaler_log.stat[i].sum / scaler_log.stat[i].n);
        }
        fprintf(stderr, "\n");
        memset(scaler_log.stat, 0, sizeof(scaler_log.stat));
        scaler_log.since = now;
    }
    pthread_mutex_unlock(&scaler_log.lock);
}

/* and the heights of the viewports the game renders to (Metal's render encoders), the most
   used first: a game's dynamic resolution renders its scene to a part of its targets */
static struct
{
    pthread_mutex_t lock;
    unsigned int height[64], count[64], used, total;
    double since;
} viewport_log = { PTHREAD_MUTEX_INITIALIZER };

static void viewport_note(double height)
{
    unsigned int h = height + 0.5, i, j, best;
    double now = host_seconds();

    pthread_mutex_lock(&viewport_log.lock);
    for (i = 0; i < viewport_log.used; i++) if (viewport_log.height[i] == h) break;
    if (i == viewport_log.used && i < 64) { viewport_log.height[i] = h; viewport_log.count[i] = 0; viewport_log.used++; }
    if (i < 64) viewport_log.count[i]++;
    viewport_log.total++;
    if (now - viewport_log.since >= 2)
    {
        fprintf(stderr, "winemac viewports: %.3f %u:", log_ms(now), viewport_log.total);
        for (j = 0; j < 10 && j < viewport_log.used; j++)
        {
            for (best = j, i = j + 1; i < viewport_log.used; i++)
                if (viewport_log.count[i] > viewport_log.count[best]) best = i;
            h = viewport_log.height[best]; viewport_log.height[best] = viewport_log.height[j]; viewport_log.height[j] = h;
            i = viewport_log.count[best]; viewport_log.count[best] = viewport_log.count[j]; viewport_log.count[j] = i;
            fprintf(stderr, " %u x%u", viewport_log.height[j], viewport_log.count[j]);
        }
        fprintf(stderr, "\n");
        viewport_log.used = viewport_log.total = 0;
        viewport_log.since = now;
    }
    pthread_mutex_unlock(&viewport_log.lock);
}

/* Metal's struct viewport */
struct viewport { double x, y, width, height, znear, zfar; };

static void viewport_hook_method(Class cls, Method method)
{
    unsigned int i;
    SEL name = method_getName(method);

    for (i = 0; i < scaler_log.nhooked; i++) if (scaler_log.hooked[i] == method) return;
    if (scaler_log.nhooked == sizeof(scaler_log.hooked) / sizeof(scaler_log.hooked[0])) return;
    scaler_log.hooked[scaler_log.nhooked++] = method;

    if (!strcmp(sel_getName(name), "setViewport:"))
    {
        void (*orig)(id, SEL, struct viewport) = (void (*)(id, SEL, struct viewport))method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(id obj, struct viewport viewport) {
            viewport_note(viewport.height);
            orig(obj, name, viewport);
        }));
    }
    else
    {
        void (*orig)(id, SEL, const struct viewport *, NSUInteger) =
            (void (*)(id, SEL, const struct viewport *, NSUInteger))method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(id obj, const struct viewport *viewports, NSUInteger count) {
            if (count) viewport_note(viewports[0].height);
            orig(obj, name, viewports, count);
        }));
    }
    fprintf(stderr, "winemac scaler: hooked -[%s %s]\n", class_getName(cls), sel_getName(name));
}

static void scaler_hook_method(Class cls, Method method, unsigned int sel)
{
    unsigned int i;
    SEL name = method_getName(method);

    for (i = 0; i < scaler_log.nhooked; i++) if (scaler_log.hooked[i] == method) return;
    if (scaler_log.nhooked == sizeof(scaler_log.hooked) / sizeof(scaler_log.hooked[0])) return;
    scaler_log.hooked[scaler_log.nhooked++] = method;

    if (sel == SCALER_SELS - 1)
    {
        void (*orig)(id, SEL, id) = (void (*)(id, SEL, id))method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(id obj, id buffer) {
            scaler_note(sel, 0);
            orig(obj, name, buffer);
        }));
    }
    else
    {
        void (*orig)(id, SEL, NSUInteger) = (void (*)(id, SEL, NSUInteger))method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(id obj, NSUInteger value) {
            scaler_note(sel, value);
            orig(obj, name, value);
        }));
    }
    fprintf(stderr, "winemac scaler: hooked -[%s %s]\n", class_getName(cls), sel_getName(name));
}

/* hook the methods in MetalFX's and D3DMetal's classes that implement them; again every
   240 frames for the first 10 times, for classes loaded later */
static void scaler_log_hook(void)
{
    unsigned int count, i, j, k, methods;
    Class *classes;

    if (scaler_log.enabled < 0) scaler_log.enabled = getenv("WINEMAC_LOG_SCALER") != NULL;
    if (!scaler_log.enabled || scaler_log.scans >= 10 || scaler_log.frames++ % 240) return;
    scaler_log.scans++;

    classes = objc_copyClassList(&count);
    for (i = 0; i < count; i++)
    {
        const char *name = class_getName(classes[i]);
        Method *list;

        if (!strncmp(name, "AGX", 3))
        {
            list = class_copyMethodList(classes[i], &methods);
            for (j = 0; j < methods; j++)
            {
                const char *sel = sel_getName(method_getName(list[j]));
                if (!strcmp(sel, "setViewport:") || !strcmp(sel, "setViewports:count:"))
                    viewport_hook_method(classes[i], list[j]);
            }
            free(list);
            continue;
        }
        if (strncmp(name, "MDE", 3) && strncmp(name, "_MFX", 4) && strncmp(name, "_M4FX", 5) &&
            strncmp(name, "_MTL4FX", 7) && strncmp(name, "MTLFX", 5) && strncmp(name, "MTL4FX", 6))
            continue;
        list = class_copyMethodList(classes[i], &methods);
        for (j = 0; j < methods; j++)
            for (k = 0; k < SCALER_SELS; k++)
                if (!strcmp(sel_getName(method_getName(list[j])), scaler_sels[k]))
                    scaler_hook_method(classes[i], list[j], k);
        free(list);
    }
    free(classes);
}


/* When a frame's GPU work is done and its drawable can be shown, for the pacer: a Metal 4
   queue (D3DMetal) shows a drawable once the work committed before -[MTL4CommandQueue
   signalDrawable:] is done, so an event the queue signals right after it tells when; a
   Metal 3 command buffer presenting one (-presentDrawable:) tells it when it completes. Also
   WINEMAC_LOG_PRESENT=1: which methods of which classes present drawables (every 2 s), and
   with 2 every drawable presented. */
static struct
{
    pthread_mutex_t lock;
    int level, scans, frames;
    Method hooked[64];
    unsigned int nhooked;
    char names[16][96];
    unsigned int counts[16], nnames;
    double since;
} present_log = { PTHREAD_MUTEX_INITIALIZER, -1 };

static void present_note(const char *cls, const char *sel)
{
    char name[96];
    unsigned int i;
    double now = host_seconds();

    if (!present_log.level) return;
    snprintf(name, sizeof(name), "%s %s", cls, sel);
    pthread_mutex_lock(&present_log.lock);
    for (i = 0; i < present_log.nnames; i++) if (!strcmp(present_log.names[i], name)) break;
    if (i == present_log.nnames && i < 16) { strcpy(present_log.names[i], name); present_log.counts[i] = 0; present_log.nnames++; }
    if (i < 16) present_log.counts[i]++;
    if (now - present_log.since >= 2)
    {
        fprintf(stderr, "winemac present: %.3f", log_ms(now));
        for (i = 0; i < present_log.nnames; i++) fprintf(stderr, ", %s x%u", present_log.names[i], present_log.counts[i]);
        fprintf(stderr, "\n");
        present_log.nnames = 0;
        present_log.since = now;
    }
    pthread_mutex_unlock(&present_log.lock);
}

/* frame id's GPU work was done at t */
static void pacer_gpu_done(uint64_t id, double t)
{
    pthread_mutex_lock(&pacer.lock);
    pacer.gpu_done[id % 64] = t;
    pacer.gpu_done_id[id % 64] = id;
    if (id > pacer.gpu_done_max)
    {
        double iv = t - pacer.gpu_done_time;
        if (id == pacer.gpu_done_max + 1 && pacer.gpu_done_time && iv > 0 && iv < 0.25)
            pacer.gpu_frame = pacer.gpu_frame ? pacer.gpu_frame + (iv - pacer.gpu_frame) * 0.1 : iv;
        pacer.gpu_done_max = id;
        pacer.gpu_done_time = t;
        pthread_cond_broadcast(&pacer.gpu_cond);
    }
    pthread_mutex_unlock(&pacer.lock);
    if (pacer.log >= 2) fprintf(stderr, "winemac pace: %.3f gpu done %llu\n", log_ms(t), (unsigned long long)id);
}

/* WINEMAC_PACE_QUEUE with frame generation: interpolation id's GPU work was done at t */
static void pacer_interp_done(uint64_t id, double t)
{
    pthread_mutex_lock(&pacer.lock);
    if (id > pacer.interps_done)
    {
        double iv = t - pacer.interp_done_time;
        if (id == pacer.interps_done + 1 && pacer.interp_done_time && iv > 0 && iv < 0.25)
            pacer.interp_frame = pacer.interp_frame ? pacer.interp_frame + (iv - pacer.interp_frame) * 0.1 : iv;
        pacer.interps_done = id;
        pacer.interp_done_time = t;
        pthread_cond_broadcast(&pacer.gpu_cond);
    }
    pthread_mutex_unlock(&pacer.lock);
    if (pacer.log >= 2) fprintf(stderr, "winemac pace: %.3f interpolation done %llu\n", log_ms(t), (unsigned long long)id);
}

/* MetalFX's frame interpolator encoded a frame into command buffer cb: a game frame was sent
   to the GPU. A Metal 3 command buffer tells when it is done; a Metal 4 one is remembered
   until it is committed (pacer_interp_committed) */
static void pacer_interpolating(id cb)
{
    double now = host_seconds();
    uint64_t frame;
    BOOL metal3 = [cb respondsToSelector:@selector(addCompletedHandler:)];

    pthread_mutex_lock(&pacer.lock);
    frame = ++pacer.interps;
    pacer.interp_at = now;
    if (!metal3)
    {
        if (!pacer.interp_cbs[frame % 8].cb) __atomic_add_fetch(&pacer.interp_cbs_used, 1, __ATOMIC_RELAXED);
        pacer.interp_cbs[frame % 8].cb = (void *)cb;
        pacer.interp_cbs[frame % 8].frame = frame;
    }
    pthread_mutex_unlock(&pacer.lock);
    if (metal3)
        [(id<MTLCommandBuffer>)cb addCompletedHandler:^(id<MTLCommandBuffer> done) { pacer_interp_done(frame, host_seconds()); }];
    if (pacer.log >= 2) fprintf(stderr, "winemac pace: %.3f interpolation %llu\n", log_ms(now), (unsigned long long)frame);
}

/* Metal 4 command buffers are being committed to queue: if one has an interpolation, an event
   the queue signals right after them tells when its GPU work is done */
static void pacer_interp_committed(id queue, const id *buffers, NSUInteger count)
{
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    static MTLSharedEventListener *listener;
    static char event_key;
    static uint64_t value;
    id<MTLSharedEvent> event;
    uint64_t frame = 0;
    NSUInteger i, j;

    if (!__atomic_load_n(&pacer.interp_cbs_used, __ATOMIC_RELAXED)) return;
    pthread_mutex_lock(&pacer.lock);
    for (i = 0; i < count; i++)
        for (j = 0; j < 8; j++)
            if (pacer.interp_cbs[j].cb && pacer.interp_cbs[j].cb == (void *)buffers[i])
            {
                if (pacer.interp_cbs[j].frame > frame) frame = pacer.interp_cbs[j].frame;
                pacer.interp_cbs[j].cb = NULL;
                __atomic_sub_fetch(&pacer.interp_cbs_used, 1, __ATOMIC_RELAXED);
            }
    pthread_mutex_unlock(&pacer.lock);
    if (!frame || ![queue respondsToSelector:@selector(signalEvent:value:)]) return;

    /* the event's values in the order they are signalled on the queue */
    pthread_mutex_lock(&lock);
    if (!listener)
        listener = [[MTLSharedEventListener alloc] initWithDispatchQueue:
                    dispatch_queue_create("winemac interpolation done", DISPATCH_QUEUE_SERIAL)];
    if (!(event = objc_getAssociatedObject(queue, &event_key)))
    {
        event = [[queue device] newSharedEvent];
        objc_setAssociatedObject(queue, &event_key, event, OBJC_ASSOCIATION_RETAIN);
        [event release];
    }
    ((void (*)(id, SEL, id, uint64_t))objc_msgSend)(queue, @selector(signalEvent:value:), event, ++value);
    [event notifyListener:listener atValue:value block:^(id<MTLSharedEvent> e, uint64_t v) {
        pacer_interp_done(frame, host_seconds());
    }];
    pthread_mutex_unlock(&lock);
}

static void present_hook_method(Class cls, Method m)
{
    unsigned int i;
    SEL sel = method_getName(m);
    const char *name = sel_getName(sel), *cname = class_getName(cls);

    for (i = 0; i < present_log.nhooked; i++) if (present_log.hooked[i] == m) return;
    if (present_log.nhooked == 64) return;

    if (!strcmp(name, "signalDrawable:"))
    {
        void (*orig)(id, SEL, id) = (void (*)(id, SEL, id))method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(id obj, id drawable) {
            static __thread int depth;  /* a subclass's method calling its superclass's */
            static id<MTLSharedEvent> event;
            static MTLSharedEventListener *listener;
            static uint64_t value;

            present_note(cname, name);
            depth++;
            orig(obj, sel, drawable);
            depth--;
            if (pacer_enabled() && !depth && [obj respondsToSelector:@selector(signalEvent:value:)])
            {
                uint64_t frame = pacer.presents;
                if (!event)
                {
                    event = [[obj device] newSharedEvent];
                    listener = [[MTLSharedEventListener alloc] initWithDispatchQueue:
                                dispatch_queue_create("winemac gpu done", DISPATCH_QUEUE_SERIAL)];
                }
                ((void (*)(id, SEL, id, uint64_t))objc_msgSend)(obj, @selector(signalEvent:value:), event, ++value);
                [event notifyListener:listener atValue:value block:^(id<MTLSharedEvent> e, uint64_t v) {
                    pacer_gpu_done(frame, host_seconds());
                }];
            }
        }));
    }
    else if (!strcmp(name, "presentDrawable:"))
    {
        void (*orig)(id, SEL, id) = (void (*)(id, SEL, id))method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(id obj, id drawable) {
            static __thread int depth;
            present_note(cname, name);
            if (pacer_enabled() && !depth)
            {
                uint64_t frame = pacer.presents;
                [(id<MTLCommandBuffer>)obj addCompletedHandler:^(id<MTLCommandBuffer> cb) { pacer_gpu_done(frame, host_seconds()); }];
            }
            depth++;
            orig(obj, sel, drawable);
            depth--;
        }));
    }
    else if (!strcmp(name, "presentDrawable:atTime:") || !strcmp(name, "presentDrawable:afterMinimumDuration:"))
    {
        void (*orig)(id, SEL, id, double) = (void (*)(id, SEL, id, double))method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(id obj, id drawable, double t) {
            static __thread int depth;
            present_note(cname, name);
            if (pacer_enabled() && !depth)
            {
                uint64_t frame = pacer.presents;
                [(id<MTLCommandBuffer>)obj addCompletedHandler:^(id<MTLCommandBuffer> cb) { pacer_gpu_done(frame, host_seconds()); }];
            }
            depth++;
            orig(obj, sel, drawable, t);
            depth--;
        }));
    }
    /* WINEMAC_PACE_DRAIN: MetalFX's frame interpolators (present_hook) and
       the Metal 4 queues their command buffers are committed to */
    else if (!strcmp(name, "encodeToCommandBuffer:"))
    {
        void (*orig)(id, SEL, id) = (void (*)(id, SEL, id))method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(id obj, id cb) {
            static __thread int depth;
            depth++;
            orig(obj, sel, cb);
            depth--;
            if (!depth && cb) pacer_interpolating(cb);
        }));
    }
    else if (!strcmp(name, "commit:count:options:"))
    {
        void (*orig)(id, SEL, const id *, NSUInteger, id) =
            (void (*)(id, SEL, const id *, NSUInteger, id))method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(id obj, const id *buffers, NSUInteger count, id options) {
            static __thread int depth;
            depth++;
            orig(obj, sel, buffers, count, options);
            depth--;
            if (!depth) pacer_interp_committed(obj, buffers, count);
        }));
    }
    else if (!strcmp(name, "commit:count:"))
    {
        void (*orig)(id, SEL, const id *, NSUInteger) = (void (*)(id, SEL, const id *, NSUInteger))method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(id obj, const id *buffers, NSUInteger count) {
            static __thread int depth;
            depth++;
            orig(obj, sel, buffers, count);
            depth--;
            if (!depth) pacer_interp_committed(obj, buffers, count);
        }));
    }
    else if (!present_log.level)
        return;
    else if (!strcmp(name, "present"))
    {
        void (*orig)(id, SEL) = (void (*)(id, SEL))method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(id obj) { present_note(cname, name); orig(obj, sel); }));
    }
    else if (!strcmp(name, "presentAtTime:") || !strcmp(name, "presentAfterMinimumDuration:"))
    {
        void (*orig)(id, SEL, double) = (void (*)(id, SEL, double))method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(id obj, double t) {
            present_note(cname, name);
            if (present_log.level >= 2) fprintf(stderr, "winemac present: %.3f %s %.4f %p\n", log_ms(host_seconds()), name, t, obj);
            orig(obj, sel, t);
        }));
    }
    else if (!strcmp(name, "waitForDrawable:"))
    {
        void (*orig)(id, SEL, id) = (void (*)(id, SEL, id))method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(id obj, id drawable) { present_note(cname, name); orig(obj, sel, drawable); }));
    }
    else return;
    present_log.hooked[present_log.nhooked++] = m;
    if (present_log.level) fprintf(stderr, "winemac present: hooked -[%s %s]\n", cname, name);
}

/* the classes presenting drawables are loaded by the time the first drawable is asked for;
   look again every 240 drawables, 10 times */
static void present_hook(void)
{
    static const char *sels[] = { "present", "presentAtTime:", "presentAfterMinimumDuration:", "presentDrawable:",
                                  "presentDrawable:atTime:", "presentDrawable:afterMinimumDuration:",
                                  "signalDrawable:", "waitForDrawable:",
                                  /* WINEMAC_PACE_DRAIN only: */
                                  "encodeToCommandBuffer:", "commit:count:", "commit:count:options:" };
    static const unsigned int queue_sels = 3;
    unsigned int count, i, j, k, methods, nsels;
    Class *classes;

    if (present_log.level < 0)
    {
        const char *s = getenv("WINEMAC_LOG_PRESENT");
        present_log.level = s ? atoi(s) : 0;
    }
    if ((!present_log.level && !pacer_enabled()) || present_log.scans >= 10 || present_log.frames++ % 240) return;
    present_log.scans++;
    nsels = sizeof(sels) / sizeof(sels[0]);
    if (!pacer_enabled() || !pacer.drain) nsels -= queue_sels;
    classes = objc_copyClassList(&count);
    for (i = 0; i < count; i++)
    {
        const char *name = class_getName(classes[i]);
        BOOL interpolator = strstr(name, "FrameInterpolator") != NULL;
        Method *list;
        if (strncmp(name, "AGX", 3) && strncmp(name, "_MTL", 4) && strncmp(name, "IOGPU", 5) &&
            strncmp(name, "CAMetal", 7) && strncmp(name, "MTL", 3) && strncmp(name, "_M4FX", 5) &&
            strncmp(name, "_MFX", 4))
            continue;
        list = class_copyMethodList(classes[i], &methods);
        for (j = 0; j < methods; j++)
            for (k = 0; k < nsels; k++)
                if (!strcmp(sel_getName(method_getName(list[j])), sels[k]) &&
                    (interpolator || strcmp(sels[k], "encodeToCommandBuffer:")))
                    present_hook_method(classes[i], list[j]);
        free(list);
    }
    free(classes);
}


/* WINEMAC_LOG_LAYERS=1: describe a game's window and layers 30, 90, 150 and 210 s into presenting, for
   why macOS composites its drawables instead of showing them direct to the display */
static void describe_layer(CALayer *layer, int depth)
{
    CALayer *sub;
    fprintf(stderr, "winemac layers: %*s%s %p frame %.0f,%.0f %.0fx%.0f opaque %d hidden %d opacity %.2f "
            "bg %d mask %d filters %d corner %.1f contents %d scale %.1f", depth * 2, "",
            class_getName([layer class]), layer, layer.frame.origin.x, layer.frame.origin.y,
            layer.frame.size.width, layer.frame.size.height, layer.opaque, layer.hidden, layer.opacity,
            layer.backgroundColor != NULL, layer.mask != nil, (int)layer.filters.count, layer.cornerRadius,
            layer.contents != nil, layer.contentsScale);
    if ([layer isKindOfClass:[CAMetalLayer class]])
    {
        CAMetalLayer *m = (CAMetalLayer *)layer;
        CGColorSpaceRef cs = m.colorspace;
        CFStringRef name = cs ? CGColorSpaceCopyName(cs) : NULL;
        fprintf(stderr, " | metal format %lu colorspace %s edr %d framebufferOnly %d displaySync %d drawable %.0fx%.0f "
                "maxDrawables %lu presentsWithTransaction %d", (unsigned long)m.pixelFormat,
                name ? [(NSString *)name UTF8String] : (cs ? "unnamed" : "none"), m.wantsExtendedDynamicRangeContent,
                m.framebufferOnly, m.displaySyncEnabled, m.drawableSize.width, m.drawableSize.height,
                (unsigned long)m.maximumDrawableCount, m.presentsWithTransaction);
        if (name) CFRelease(name);
    }
    fprintf(stderr, "\n");
    for (sub in layer.sublayers) describe_layer(sub, depth + 1);
}

static void layer_log(CAMetalLayer *layer)
{
    static int enabled = -1, done;
    static double first;
    NSView *view;
    NSWindow *window;

    if (enabled < 0) enabled = getenv("WINEMAC_LOG_LAYERS") != NULL;
    if (!enabled || done >= 4) return;
    if (!first) first = host_seconds();
    if (host_seconds() - first < 30 + 60 * done) return;
    done++;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSView *v = [layer.delegate isKindOfClass:[NSView class]] ? (NSView *)layer.delegate : nil;
        NSWindow *w = v.window;
        NSScreen *screen = w.screen;
        CALayer *root = w.contentView.superview.layer ? w.contentView.superview.layer : w.contentView.layer;

        fprintf(stderr, "winemac layers: window %s %p frame %.0f,%.0f %.0fx%.0f style %#lx opaque %d alpha %.2f "
                "fullscreen %d level %ld key %d main %d appActive %d occlusion %#lx hasShadow %d\n",
                class_getName([w class]), w, w.frame.origin.x, w.frame.origin.y, w.frame.size.width,
                w.frame.size.height, (unsigned long)w.styleMask, w.opaque, w.alphaValue,
                (w.styleMask & NSWindowStyleMaskFullScreen) != 0, (long)w.level, w.keyWindow, w.mainWindow,
                NSApp.active, (unsigned long)w.occlusionState, w.hasShadow);
        fprintf(stderr, "winemac layers: screen %.0fx%.0f, menu bar visible %d, presentation options %#lx\n",
                screen.frame.size.width, screen.frame.size.height, [NSMenu menuBarVisible],
                (unsigned long)NSApp.currentSystemPresentationOptions);
        for (v = w.contentView; v; v = v.superview)
            fprintf(stderr, "winemac layers: view chain %s opaque %d wantsLayer %d\n", class_getName([v class]),
                    v.opaque, v.wantsLayer);
        if (root) describe_layer(root, 0);
    });
    (void)view; (void)window;
}


/* WINEMAC_LAYER_8BIT=1 (per game): a 10-bit SDR layer (MTLPixelFormatRGB10A2Unorm or BGR10A2Unorm, as D3DMetal
   makes for Unreal Engine 5's default back buffer) becomes 8-bit BGRA8Unorm while its colorspace is sRGB and it
   doesn't want extended dynamic range: macOS composites the 10-bit layer and shows its frames on its own 4.17 ms
   steps, an 8-bit one covering the screen can go direct to the display (and follow the frames in macOS's full
   screen). HDR layers (PQ or any other colorspace, or EDR) keep their format. D3DMetal sets the format, colorspace
   and EDR flag in any order, so each of them decides again. */
static BOOL layer_8bit(void)
{
    static int enabled = -1;
    if (enabled < 0)
    {
        const char *s = getenv("WINEMAC_LAYER_8BIT");
        enabled = s && atoi(s) == 1;
    }
    return enabled;
}

static BOOL layer_log_formats(void)
{
    static int enabled = -1;
    if (enabled < 0) enabled = getenv("WINEMAC_LOG_LAYERS") != NULL;
    return enabled;
}

static BOOL colorspace_is_srgb(CGColorSpaceRef cs)
{
    CFStringRef name = cs ? CGColorSpaceCopyName(cs) : NULL;
    BOOL ret = name && CFEqual(name, kCGColorSpaceSRGB);
    if (name) CFRelease(name);
    return ret;
}

@implementation WineMetalLayer
{
    MTLPixelFormat requested_format;
    BOOL format_requested;
}

    - (void) applyFormatOverride
    {
        MTLPixelFormat want, now;
        CGColorSpaceRef cs;

        if (!format_requested) return;
        want = requested_format;
        cs = self.colorspace;
        if ((want == MTLPixelFormatRGB10A2Unorm || want == MTLPixelFormatBGR10A2Unorm) &&
            colorspace_is_srgb(cs) && !self.wantsExtendedDynamicRangeContent)
            want = MTLPixelFormatBGRA8Unorm;
        now = [super pixelFormat];
        if (now == want) return;
        [super setPixelFormat:want];
        if (layer_log_formats())
        {
            CFStringRef name = cs ? CGColorSpaceCopyName(cs) : NULL;
            fprintf(stderr, "winemac layers: %p pixel format %lu -> %lu (requested %lu, colorspace %s, edr %d)\n",
                    self, (unsigned long)now, (unsigned long)want, (unsigned long)requested_format,
                    name ? [(NSString *)name UTF8String] : (cs ? "unnamed" : "none"),
                    self.wantsExtendedDynamicRangeContent);
            if (name) CFRelease(name);
        }
    }

    - (void) setPixelFormat:(MTLPixelFormat)format
    {
        if (!layer_8bit())
        {
            [super setPixelFormat:format];
            return;
        }
        requested_format = format;
        format_requested = YES;
        [self applyFormatOverride];
    }

    - (void) setColorspace:(CGColorSpaceRef)colorspace
    {
        [super setColorspace:colorspace];
        if (layer_8bit()) [self applyFormatOverride];
    }

    - (void) setWantsExtendedDynamicRangeContent:(BOOL)wants
    {
        [super setWantsExtendedDynamicRangeContent:wants];
        if (layer_8bit()) [self applyFormatOverride];
    }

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
        uint64_t pace_frame = 0, pace_id = pacer_enabled() ? pacer_frame_presenting(&pace_frame) : 0;

        scaler_log_hook();
        present_hook();
        layer_log(self);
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
        if (drawable && layer_log_formats())
        {
            static MTLPixelFormat logged;
            if (drawable.texture.pixelFormat != logged)
            {
                logged = drawable.texture.pixelFormat;
                fprintf(stderr, "winemac layers: %p drawable texture format %lu (layer %lu)\n", self,
                        (unsigned long)logged, (unsigned long)[super pixelFormat]);
            }
        }
        if (pace_id && drawable)
            [drawable addPresentedHandler:^(id<MTLDrawable> shown) { pacer_presented(pace_id, pace_frame, shown.presentedTime); }];
        return drawable;
    }

@end

#endif
