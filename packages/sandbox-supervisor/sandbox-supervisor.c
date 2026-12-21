/*
 * sandbox-supervisor: a minimal process supervisor for sandbox-exec wrappers.
 *
 * The shell-based alternative (background + wait + traps) has unavoidable
 * races: a child that exits at the same instant as a forwarded signal can
 * corrupt the reported status, and a signal received between launching the
 * child and recording its PID is silently dropped. This supervisor does the
 * work with explicit signal masking + waitpid(2)/EINTR handling:
 *
 *   - HUP/INT/TERM are BLOCKED before installing handlers and fork(), so a
 *     termination signal arriving during startup is held as pending and
 *     delivered after the parent records the child PID (never dropped).
 *   - The parent forwards HUP/INT/TERM to the supervised child.
 *   - The child restores the caller's signal mask and default dispositions
 *     before execvp(), so the sandboxed agent sees normal signal semantics.
 *   - The parent waits with waitpid(2), handling EINTR, and returns the
 *     child's real exit status (re-raising the terminating signal on signal
 *     death).
 *   - After the child is reaped, child_pid is cleared while signals are
 *     blocked, so a late signal cannot kill a recycled PID.
 *   - A cleanup directory (the wrapper's per-invocation temp dir) is removed
 *     only after the child has exited, so a signal sent to the wrapper never
 *     removes the temp dir while the agent is still running.
 *
 * The child is the `sandbox-exec` binary, which replaces itself (exec) with
 * the agent process; the supervisor therefore supervises the agent directly.
 *
 * Usage: sandbox-supervisor [--cleanup DIR] -- COMMAND [ARGS...]
 */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static volatile sig_atomic_t child_pid = -1;

static void forward_signal(int sig) {
  /* Async-signal-safe: forwards termination signals to the supervised child.
   * Signals arriving before fork() (or after reap) see child_pid <= 0 and are
   * no-ops; during startup they are held blocked and delivered only after the
   * PID is recorded. */
  if (child_pid > 0) {
    kill((pid_t)child_pid, sig);
  }
}

/* Block SIGHUP/SIGINT/SIGTERM, capturing the previous mask for later restore. */
static int block_term_signals(sigset_t *oldset) {
  sigset_t set;
  sigemptyset(&set);
  sigaddset(&set, SIGHUP);
  sigaddset(&set, SIGINT);
  sigaddset(&set, SIGTERM);
  return sigprocmask(SIG_SETMASK, &set, oldset);
}

static int restore_signal_mask(const sigset_t *set) {
  return sigprocmask(SIG_SETMASK, set, NULL);
}

static int install_forwarders(void) {
  struct sigaction act;
  memset(&act, 0, sizeof(act));
  act.sa_handler = forward_signal;
  if (sigaction(SIGHUP, &act, NULL) != 0 ||
      sigaction(SIGINT, &act, NULL) != 0 ||
      sigaction(SIGTERM, &act, NULL) != 0) {
    return -1;
  }
  return 0;
}

static void restore_default_dispositions(void) {
  struct sigaction def;
  memset(&def, 0, sizeof(def));
  def.sa_handler = SIG_DFL;
  (void)sigaction(SIGHUP, &def, NULL);
  (void)sigaction(SIGINT, &def, NULL);
  (void)sigaction(SIGTERM, &def, NULL);
}

/* Recursively remove the contents of an already-open directory. All
 * traversal is fd-relative with O_NOFOLLOW/AT_SYMLINK_NOFOLLOW, so symlinks
 * (including a replaced temp root) are never followed and path races cannot
 * redirect deletion outside the directory that was validated. */
static int remove_contents(int rootfd) {
  int scanfd = dup(rootfd);
  if (scanfd < 0) {
    return -1;
  }
  DIR *dir = fdopendir(scanfd);
  if (dir == NULL) {
    close(scanfd);
    return -1;
  }

  int rc = 0;
  struct dirent *entry;
  errno = 0;
  while ((entry = readdir(dir)) != NULL) {
    if (strcmp(entry->d_name, ".") == 0 ||
        strcmp(entry->d_name, "..") == 0) {
      errno = 0;
      continue;
    }
    struct stat st;
    if (fstatat(dirfd(dir), entry->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
      rc = -1;
      break;
    }
    if (S_ISDIR(st.st_mode)) {
      int sub = openat(dirfd(dir), entry->d_name,
                       O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
      if (sub < 0) {
        rc = -1;
        break;
      }
      if (remove_contents(sub) != 0) {
        rc = -1;
      }
      close(sub);
      if (rc == 0 && unlinkat(dirfd(dir), entry->d_name, AT_REMOVEDIR) != 0) {
        rc = -1;
        break;
      }
    } else if (unlinkat(dirfd(dir), entry->d_name, 0) != 0) {
      rc = -1;
      break;
    }
    errno = 0;
  }
  if (errno != 0) {
    rc = -1;
  }
  closedir(dir);
  return rc;
}

static int remove_tree(const char *path) {
  const char *slash = strrchr(path, '/');
  if (slash == NULL || slash == path || slash[1] == '\0') {
    errno = EINVAL;
    return -1;
  }
  size_t parent_len = (size_t)(slash - path);
  char *parent_path = malloc(parent_len + 1);
  if (parent_path == NULL) {
    return -1;
  }
  memcpy(parent_path, path, parent_len);
  parent_path[parent_len] = '\0';
  const char *base = slash + 1;

  int parent_fd = open(parent_path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
  free(parent_path);
  if (parent_fd < 0) {
    return -1;
  }
  struct stat parent_st;
  if (fstat(parent_fd, &parent_st) != 0 || !S_ISDIR(parent_st.st_mode)) {
    close(parent_fd);
    errno = EPERM;
    return -1;
  }

  int fd = openat(parent_fd, base, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
  if (fd < 0) {
    close(parent_fd);
    return -1;
  }
  struct stat st;
  if (fstat(fd, &st) != 0 || !S_ISDIR(st.st_mode) ||
      st.st_uid != geteuid() || (st.st_mode & 0777) != 0700) {
    close(fd);
    close(parent_fd);
    errno = EPERM;
    return -1;
  }
  int rc = remove_contents(fd);
  close(fd);
  if (rc == 0) {
    /* Re-check that the name still resolves to the exact directory we
     * emptied before removing it. Same-UID concurrent replacement after this
     * check is outside the threat model (the wrapper owns the 0700 dir). */
    struct stat check_st;
    if (fstatat(parent_fd, base, &check_st, AT_SYMLINK_NOFOLLOW) != 0 ||
        !S_ISDIR(check_st.st_mode) || check_st.st_dev != st.st_dev ||
        check_st.st_ino != st.st_ino) {
      errno = ESTALE;
      rc = -1;
    } else if (unlinkat(parent_fd, base, AT_REMOVEDIR) != 0) {
      rc = -1;
    }
  }
  close(parent_fd);
  return rc;
}

/* The wrapper always passes its own private mktemp dir under a system temp
 * root. Restrict cleanup to those known shapes as defense in depth against a
 * malformed invocation deleting an arbitrary tree. */
static int validate_cleanup_path(const char *path) {
  if (path == NULL || path[0] != '/' || strcmp(path, "/") == 0) {
    return 0;
  }
  if (strncmp(path, "/private/var/folders/", 21) != 0 &&
      strncmp(path, "/private/tmp/", 13) != 0) {
    return 0;
  }
  if (strstr(path, "/..") != NULL || strstr(path, "/./") != NULL) {
    return 0;
  }
  const char *base = strrchr(path, '/');
  if (base == NULL || base[1] == '\0') {
    return 0;
  }
  base++;
  return strncmp(base, "pi-cloud.", 9) == 0 ||
         strncmp(base, "pi-free.", 8) == 0 ||
         strncmp(base, "claude-cloud.", 13) == 0;
}

int main(int argc, char **argv) {
  const char *cleanup_dir = NULL;
  int i = 1;

  if (argc >= 3 && strcmp(argv[1], "--cleanup") == 0) {
    cleanup_dir = argv[2];
    i = 3;
  }
  if (i >= argc || strcmp(argv[i], "--") != 0) {
    fprintf(stderr, "usage: sandbox-supervisor [--cleanup DIR] -- COMMAND [ARGS...]\n");
    return 2;
  }
  char **cmd = &argv[i + 1];
  if (cmd == NULL || cmd[0] == NULL) {
    fprintf(stderr, "sandbox-supervisor: no command\n");
    return 2;
  }
  if (cleanup_dir != NULL && !validate_cleanup_path(cleanup_dir)) {
    fprintf(stderr, "sandbox-supervisor: refusing unsafe cleanup path: %s\n",
            cleanup_dir);
    return 2;
  }

  sigset_t orig_mask;
  if (block_term_signals(&orig_mask) != 0) {
    perror("sigprocmask");
    return 1;
  }
  if (install_forwarders() != 0) {
    perror("sigaction");
    (void)restore_signal_mask(&orig_mask);
    return 1;
  }

  child_pid = fork();
  if (child_pid < 0) {
    perror("fork");
    (void)restore_signal_mask(&orig_mask);
    if (cleanup_dir != NULL &&
        remove_tree(cleanup_dir) != 0) {
      fprintf(stderr, "sandbox-supervisor: warning: failed to remove %s\n",
              cleanup_dir);
    }
    return 1;
  }
  if (child_pid == 0) {
    /* Child: hand the process back to the caller's signal environment, then
     * exec the command (sandbox-exec), which execs the agent binary. */
    child_pid = -1;
    restore_default_dispositions();
    (void)restore_signal_mask(&orig_mask);
    execvp(cmd[0], cmd);
    perror("execvp");
    _exit(127);
  }

  /* Parent: resume normal signal delivery; pending startup signals (which
   * arrived while blocked) are now delivered and forwarded to the child. */
  if (restore_signal_mask(&orig_mask) != 0) {
    perror("sigprocmask");
    /* Fail closed but keep waiting so the child is not orphaned. */
  }

  int status = 0;
  int wait_error = 0;
  for (;;) {
    pid_t r = waitpid((pid_t)child_pid, &status, 0);
    if (r < 0 && errno == EINTR) {
      continue;
    }
    if (r < 0) {
      perror("waitpid");
      wait_error = 1;
    }
    break;
  }

  /* Reap done. Clear the child PID while termination signals are blocked so a
   * late signal cannot kill a recycled PID, then remove the temp dir. */
  sigset_t reap_mask;
  (void)block_term_signals(&reap_mask);
  child_pid = -1;

  if (cleanup_dir != NULL && remove_tree(cleanup_dir) != 0) {
    fprintf(stderr, "sandbox-supervisor: warning: failed to remove %s\n",
            cleanup_dir);
  }

  if (wait_error) {
    return 1;
  }
  if (WIFEXITED(status)) {
    return WEXITSTATUS(status);
  }
  if (WIFSIGNALED(status)) {
    int sig = WTERMSIG(status);
    /* Re-raise with the default disposition so the caller observes normal
     * signal death; unblock first so the raise can be delivered. */
    (void)restore_default_dispositions();
    (void)restore_signal_mask(&reap_mask);
    raise(sig);
    return 128 + sig;
  }
  return 1;
}