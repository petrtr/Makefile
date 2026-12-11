#ifndef CPTY_H
#define CPTY_H

#include <sys/types.h>

/// Запускает программу в новом псевдотерминале и новой сессии (терминал становится управляющим,
/// поэтому Ctrl+C из терминала доходит до процессов как SIGINT).
/// В дочернем процессе до exec включается IUTF8 (Backspace стирает символ UTF-8 целиком),
/// сигналы возвращаются к поведению по умолчанию, текущая папка меняется на `cwd`.
/// Возвращает pid или -1 (errno задан); в `master_fd` — ведущая сторона терминала.
pid_t cpty_spawn(const char *path, char *const argv[], char *const envp[], const char *cwd,
                 unsigned short cols, unsigned short rows, int *master_fd);

/// Новый размер терминала (процессы получают SIGWINCH). 0 — успех.
int cpty_set_size(int master_fd, unsigned short cols, unsigned short rows);

/// 1 — эхо выключено при построчном вводе: программа ждёт скрытый ввод (пароль).
int cpty_echo_disabled(int master_fd);

/// Код завершения из статуса waitpid: код выхода или 128 + номер сигнала.
int cpty_exit_code(int status);

#endif
