#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

int ub_install(const char *archive, const char *dest);
int ub_start(const char *root, int cols, int rows, void (*output)(const void *,size_t), void (*done)(int));
int ub_input(const void *data, size_t count);
void ub_resize(int cols,int rows);
void ub_flush(void);
#ifdef __APPLE__
bool ub_debugged(void);
bool ub_permanent(void);
int ub_acquire(bool modern, char *reason, size_t size);
#endif
