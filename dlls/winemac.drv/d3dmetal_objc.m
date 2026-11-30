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

#pragma GCC diagnostic ignored "-Wdeclaration-after-statement"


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

        return [super nextDrawable];
    }

@end

#endif
