/* meet-headset-launch cmd [args...]: runs cmd and waits for it. launchd starts this
 * binary, so TCC charges cmd's microphone and camera use to it (its Info.plist has the
 * usage strings, its signature keeps the grant across rebuilds). SIGTERM is passed on. */
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <sys/wait.h>

extern char **environ;
static pid_t child;
static void forward(int sig) { if (child > 0) kill(child, sig); }

int main(int argc, char **argv) {
  if (argc < 2) return 2;
  signal(SIGTERM, forward);
  signal(SIGINT, forward);
  if (posix_spawn(&child, argv[1], NULL, NULL, argv + 1, environ) != 0) { perror(argv[1]); return 1; }
  int status;
  while (waitpid(child, &status, 0) < 0) {}
  return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}
