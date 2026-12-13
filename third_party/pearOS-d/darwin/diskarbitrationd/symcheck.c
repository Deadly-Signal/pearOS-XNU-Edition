/* symcheck NAMEFILE: which of the names the daemon looks up flat does no loaded library export?  (A call to one of those jumps to address 0.)  Linked against the same libraries as the daemon. */
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv)
{
	char line[512];
	int missing = 0, total = 0;
	FILE *f = argc > 1 ? fopen(argv[1], "r") : stdin;

	if (f == NULL) return 2;
	while (fgets(line, sizeof(line), f) != NULL) {
		line[strcspn(line, "\r\n")] = 0;
		if (line[0] != '_' || strcmp(line, "dyld_stub_binder") == 0) continue;
		total++;
		if (dlsym(RTLD_DEFAULT, line + 1) == NULL) { printf("missing: %s\n", line); missing++; }
	}
	printf("%d of %d names are missing\n", missing, total);
	return missing != 0;
}
