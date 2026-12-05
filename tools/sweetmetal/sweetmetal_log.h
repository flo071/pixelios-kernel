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

static void
smtl_log(const char *fmt, ...)
{
	char msg[384];
	char line[512];
	const char *proc;
	va_list ap;
	int n;

	va_start(ap, fmt);
	vsnprintf(msg, sizeof(msg), fmt, ap);
	va_end(ap);

	proc = getprogname();
	n = snprintf(line, sizeof(line), SMTL_TAG ": [%d %s] %s\n", (int)getpid(),
	    proc != NULL ? proc : "?", msg);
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
