/* Host stand-in for the NDK's android/log.h: logging is dropped unless a test sets tests_log_hook. */
#ifndef TESTS_ANDROID_LOG_H
#define TESTS_ANDROID_LOG_H

enum {
  ANDROID_LOG_VERBOSE = 2,
  ANDROID_LOG_DEBUG,
  ANDROID_LOG_INFO,
  ANDROID_LOG_WARN,
  ANDROID_LOG_ERROR,
  ANDROID_LOG_FATAL
};

#include <stdarg.h>
#include <stdio.h>

/* a test may set this to get the text of each message; unset, logging is dropped */
static void (*tests_log_hook)(const char *text);

static inline int __android_log_print(int prio, const char *tag, const char *fmt, ...) {
  (void)prio; (void)tag;
  if (tests_log_hook) {
    char text[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(text, sizeof(text), fmt, ap);
    va_end(ap);
    tests_log_hook(text);
  }

  return 0;
}

#endif
