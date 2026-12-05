// A process the user who starts it may not signal. Installed setuid root, it
// makes root its real and saved uid too, says `unkillable` on stdout, closes
// its output so the run's pipes can drain, and sleeps argv[1] seconds.
// test/unkillable_test.dart runs it; the CI job `unkillable` builds it.
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int main(int argc, char **argv) {
  if (setresuid(0, 0, 0) != 0) {
    perror("unkillable: setresuid (not installed setuid root?)");
    return 3;
  }
  printf("unkillable\n");
  fflush(stdout);
  fclose(stdout);
  fclose(stderr);
  sleep(argc > 1 ? (unsigned)atoi(argv[1]) : 5);
  return 0;
}
