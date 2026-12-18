/* Check both transferred area and exact pixels against a full composition. */
#include "ws.h"
#include <stdio.h>
#include <string.h>

extern void ws_compose_with_stationary_cursor(ws_server *, ws_surface *);

int main(void)
{
	const ws_rect screen = {0, 0, 800, 600};
	ws_server *s = ws_server_new(screen.w, screen.h);
	ws_surface *frame = ws_surface_new(screen.w, screen.h);
	ws_surface *reference = ws_surface_new(screen.w, screen.h);
	ws_wid id = ws_create_window(s, screen);
	ws_surface *back = ws_window_backing(s, id);
	ws_fill(back, screen, 0.2, 0.4, 0.6, 1);
	ws_order_window(s, id, WS_ABOVE, 0);
	ws_server_mouse(s, 100, 100, 0);
	ws_compose_scene(s, frame);
	ws_draw_cursor(s, frame);

	/* A distant animation, an overlapping update, then a real cursor move. */
	ws_rect changes[] = {{700, 500, 64, 59}, {101, 101, 6, 6}};
	for (int i = 0; i < 3; ++i) {
		if (i < 2) {
			ws_fill(back, changes[i], 1, 0.5, 0.3, 1);
			ws_window_damage(s, id, &changes[i]);
			ws_compose_with_stationary_cursor(s, frame);
		} else {
			ws_server_mouse(s, 160, 130, 0);
			ws_compose_scene(s, frame);
			ws_draw_cursor(s, frame);
		}
		ws_rect damage;
		if (!ws_server_present_rect(s, &damage) ||
		    (!i && (damage.w != changes[i].w || damage.h != changes[i].h))) {
			fprintf(stderr, "unexpected transfer on frame %d\n", i);
			return 1;
		}
		ws_compose_scene_full(s, reference);
		ws_draw_cursor(s, reference);
		if (memcmp(frame->px, reference->px, frame->stride * frame->h)) {
			fprintf(stderr, "cursor pixels differ on frame %d\n", i);
			return 1;
		}
	}
	ws_surface_free(frame);
	ws_surface_free(reference);
	ws_server_free(s);
	return 0;
}
