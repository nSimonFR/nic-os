/* shortcuts-copy [cmd args...]: snapshots the Shortcuts database, then execs cmd.
 * The only binary holding Full Disk Access for shortcuts-backup.nix. TCC charges
 * the sqlite3 child to this process (launchd starts it), so the grant sits here
 * and covers that one fixed read; cmd runs after the exec, without it. */
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

int main(int argc, char **argv) {
  const char *home = getenv("HOME");
  const char *rel[] = {"Library/Shortcuts/Shortcuts.sqlite",
                       "Library/Group Containers/group.com.apple.shortcuts/Shortcuts.sqlite"};
  char src[1024], dst[1024], cmd[1100];
  struct stat st;
  int found = 0;
  if (!home) return 2;
  for (unsigned i = 0; i < sizeof rel / sizeof *rel && !found; i++) {
    snprintf(src, sizeof src, "%s/%s", home, rel[i]);
    found = stat(src, &st) == 0;
  }
  if (!found) {
    fprintf(stderr, "Shortcuts.sqlite not readable: Full Disk Access missing?\n");
    return 1;
  }
  snprintf(dst, sizeof dst, "%s/.local/state/shortcuts-backup/Shortcuts.sqlite", home);
  snprintf(cmd, sizeof cmd, ".backup '%s'", dst);
  char *args[] = {"sqlite3", "-readonly", src, cmd, NULL};
  pid_t pid;
  int status;
  if (posix_spawn(&pid, "/usr/bin/sqlite3", NULL, NULL, args, environ) != 0) return 1;
  if (waitpid(pid, &status, 0) < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) return 1;
  if (argc > 1) {
    execv(argv[1], argv + 1);
    perror("execv");
    return 1;
  }
  return 0;
}
