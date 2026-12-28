/*
 * sweetmetal_log.h: one line of SweetMetal logging, to the USB console, stderr and a file.
 *
 * The iOS console loses lines when the USB gadget is busy and a launchd job's stderr does not
 * reach /dev/console, both seen with the Mesa test (xnu patch 0425 notes, runs csf13/14/27).
 * So every line goes to all three sinks; the file under /private/var/dev survives a dropped
 * console line and is read back over USB after the run. No locking: lines are short and
 * O_APPEND writes of one buffer do not interleave in practice for this diagnostic stage.
 */
#ifndef SWEETMETAL_LOG_H
#define SWEETMETAL_LOG_H

#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define SMTL_LOG_FILE "/private/var/dev/sweetmetal.log"
#define SMTL_TAG      "SWEET MTL"

static int smtl_log_fd = -1;

/*
 * Per call site (format string) the first SMTL_LOG_FIRST lines go out, then one in SMTL_LOG_EVERY with its count:
 * CA's per-frame messages (draws, unsupported selectors, allocation failures) drowned the USB log within three
 * minutes in run cycle-20261218T061058Z and the capture stopped. The constant-set lines (FCV, relogged with
 * "%s @%u") and the missing-variant line are never limited: gen-ca-variants.py needs every one.
 */
#define SMTL_LOG_FIRST 40
#define SMTL_LOG_EVERY 1000
#define SMTL_LOG_SITES 512

static unsigned long
smtl_log_count(const char *fmt)
{
	static struct { const char *fmt; unsigned long n; } site[SMTL_LOG_SITES];
	unsigned h = (unsigned)(((unsigned long)fmt >> 3) * 2654435761u) % SMTL_LOG_SITES;

	for (unsigned k = 0; k < SMTL_LOG_SITES; k++, h = (h + 1) % SMTL_LOG_SITES) {
		if (site[h].fmt == fmt || site[h].fmt == NULL) {
			site[h].fmt = fmt;
			return ++site[h].n;
		}
	}
	return 1;	/* table full: no limit */
}

static void
smtl_log(const char *fmt, ...)
{
	char msg[384];
	char line[512];
	const char *proc;
	va_list ap;
	int n;
	unsigned long count = 1;

	if (strncmp(fmt, "ONCE ", 5) == 0) {
		/* one line per distinct message (texture shapes, pass targets, pipelines per target), never limited */
		static uint64_t seen[4096];
		static unsigned used;
		uint64_t h = 1469598103934665603ull;
		unsigned k, probes = 0;

		va_start(ap, fmt);
		vsnprintf(msg, sizeof(msg), fmt + 5, ap);
		va_end(ap);
		for (const char *c = msg; *c != 0; c++) {
			h = (h ^ (unsigned char)*c) * 1099511628211ull;
		}
		h |= 1;
		/*
		 * Bounded probe: with all 4096 slots taken the old loop never ended. backboardd's render thread spun here
		 * for good after a few minutes of use (run cycle-20261218T194342Z, stall witness: smtl_log from
		 * logDraw). A full table now keeps further new messages quiet.
		 */
		for (k = (unsigned)(h % 4096); seen[k] != 0 && seen[k] != h && probes < 4096; k = (k + 1) % 4096) {
			probes++;
		}
		if (probes >= 4096 || seen[k] == h || used >= 4096 - 64) {
			return;
		}
		seen[k] = h;
		used++;
		fmt = "%s";
		smtl_log(fmt, msg);
		return;
	}
	/* "PASS " lines (SMTL_PASS_DUMP, a bounded diagnostic window) are never limited */
	if (strncmp(fmt, "FCV", 3) != 0 && strncmp(fmt, "%s @", 4) != 0 && strncmp(fmt, "PASS ", 5) != 0 &&
	    strstr(fmt, "no variant") == NULL &&
	    strcmp(fmt, "%s") != 0) {
		count = smtl_log_count(fmt);
		if (count > SMTL_LOG_FIRST && count % SMTL_LOG_EVERY != 0) {
			return;
		}
	}
	va_start(ap, fmt);
	vsnprintf(msg, sizeof(msg), fmt, ap);
	va_end(ap);

	proc = getprogname();
	if (count > SMTL_LOG_FIRST) {
		n = snprintf(line, sizeof(line), SMTL_TAG ": [%d %s] %s (line %lu of this kind)\n", (int)getpid(),
		    proc != NULL ? proc : "?", msg, count);
	} else {
		n = snprintf(line, sizeof(line), SMTL_TAG ": [%d %s] %s\n", (int)getpid(),
		    proc != NULL ? proc : "?", msg);
	}
	if (n <= 0) {
		return;
	}
	if (n > (int)sizeof(line) - 1) {
		n = (int)sizeof(line) - 1;
	}

	if (smtl_log_fd < 0) {
		smtl_log_fd = open(SMTL_LOG_FILE, O_WRONLY | O_CREAT | O_APPEND, 0644);
	}
	if (smtl_log_fd >= 0) {
		(void)write(smtl_log_fd, line, (size_t)n);
	}
	(void)write(STDERR_FILENO, line, (size_t)n);
	{
		int fd = open("/dev/console", O_WRONLY | O_NOCTTY);
		if (fd >= 0) {
			(void)write(fd, line, (size_t)n);
			(void)close(fd);
		}
	}
}

#endif /* SWEETMETAL_LOG_H */
