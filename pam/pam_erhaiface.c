/*
 * pam_erhaiface.c — macOS OpenPAM module for local face authentication via erhai-face.
 *
 * Installed at: /usr/local/lib/pam/pam_erhaiface.so
 * Referenced in: /etc/pam.d/sudo_local
 *   auth       sufficient     /usr/local/lib/pam/pam_erhaiface.so
 *
 * Always fails open to the next PAM module (PAM_IGNORE) on SSH sessions, non-TTY,
 * missing templates, paused state, timeout, or verification mismatch.
 */

#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <limits.h>
#include <pwd.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include <security/pam_appl.h>
#include <security/pam_modules.h>

#define ERHAI_FACE_BIN "/usr/local/bin/erhai-face"
#define ERHAI_FACE_TIMEOUT_MS 6500

static void send_pam_info(pam_handle_t *pamh, int flags, const char *text) {
    if (flags & PAM_SILENT) {
        return;
    }
    const struct pam_conv *conv = NULL;
    if (pam_get_item(pamh, PAM_CONV, (const void **)&conv) != PAM_SUCCESS || !conv || !conv->conv) {
        return;
    }
    struct pam_message msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_style = PAM_TEXT_INFO;
    msg.msg = (char *)text;
    const struct pam_message *msgs[1] = { &msg };
    struct pam_response *resp = NULL;
    (void)conv->conv(1, msgs, &resp, conv->appdata_ptr);
    if (resp) {
        if (resp->resp) {
            free(resp->resp);
        }
        free(resp);
    }
}

static int is_ssh_session(void) {
    return getenv("SSH_CONNECTION") != NULL ||
           getenv("SSH_TTY") != NULL ||
           getenv("SSH_CLIENT") != NULL;
}

#define ERHAI_FACE_BIN_DIR "/usr/local/bin"
#define ERHAI_FACE_LIB_DIR "/usr/local/lib/erhai-face"

static int verify_dir_safe(const char *dir_path, int must_exist) {
    struct stat st;
    if (lstat(dir_path, &st) != 0) {
        return must_exist ? 0 : 1;
    }
    if (!S_ISDIR(st.st_mode)) {
        return 0;
    }
    if (st.st_uid != 0) {
        return 0;
    }
    if ((st.st_mode & (S_IWGRP | S_IWOTH)) != 0) {
        return 0;
    }
    return 1;
}

static int verify_binary_safe(const char *path) {
    if (!verify_dir_safe(ERHAI_FACE_BIN_DIR, 1)) {
        return 0;
    }
    if (!verify_dir_safe(ERHAI_FACE_LIB_DIR, 0)) {
        return 0;
    }
    struct stat st;
    if (lstat(path, &st) != 0) {
        return 0;
    }
    if (!S_ISREG(st.st_mode)) {
        return 0;
    }
    /* Require root ownership and no group/other write bits */
    if (st.st_uid != 0) {
        return 0;
    }
    if ((st.st_mode & (S_IWGRP | S_IWOTH)) != 0) {
        return 0;
    }
    if ((st.st_mode & S_IXUSR) == 0) {
        return 0;
    }
    return 1;
}

static int user_has_active_templates(const struct passwd *pw, char *config_dir_out, size_t config_dir_sz) {
    int n = snprintf(config_dir_out, config_dir_sz, "%s/.config/erhai-face", pw->pw_dir);
    if (n <= 0 || (size_t)n >= config_dir_sz) {
        return 0;
    }

    char paused_path[PATH_MAX];
    n = snprintf(paused_path, sizeof(paused_path), "%s/paused", config_dir_out);
    if (n > 0 && (size_t)n < sizeof(paused_path) && access(paused_path, F_OK) == 0) {
        return 0;
    }

    char tpl_path[PATH_MAX];
    n = snprintf(tpl_path, sizeof(tpl_path), "%s/templates.json", config_dir_out);
    if (n <= 0 || (size_t)n >= sizeof(tpl_path)) {
        return 0;
    }

    struct stat st;
    if (lstat(tpl_path, &st) != 0) {
        return 0;
    }
    if (!S_ISREG(st.st_mode) || st.st_size < 16) {
        return 0;
    }
    if (st.st_uid != pw->pw_uid) {
        return 0;
    }
    if ((st.st_mode & S_IWOTH) != 0) {
        return 0;
    }
    return 1;
}

static int run_verify_as_user(const struct passwd *pw, const char *config_dir) {
    pid_t pid = fork();
    if (pid < 0) {
        return -1;
    }

    if (pid == 0) {
        /* Child: redirect stdin/stdout/stderr to /dev/null unless debugging */
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDOUT_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > STDERR_FILENO) {
                close(devnull);
            }
        }

        /* Drop privileges to the authenticating user */
        if (setgid(pw->pw_gid) != 0) {
            _exit(126);
        }
        if (initgroups(pw->pw_name, pw->pw_gid) != 0) {
            _exit(126);
        }
        if (setuid(pw->pw_uid) != 0) {
            _exit(126);
        }

        char home_env[PATH_MAX + 8];
        char user_env[256];
        char tmp_env[] = "TMPDIR=/tmp";
        char path_env[] = "PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
        snprintf(home_env, sizeof(home_env), "HOME=%s", pw->pw_dir);
        snprintf(user_env, sizeof(user_env), "USER=%s", pw->pw_name);
        char *clean_env[] = { home_env, user_env, tmp_env, path_env, NULL };

        char *argv[] = {
            (char *)ERHAI_FACE_BIN,
            (char *)"verify",
            (char *)"--config-dir",
            (char *)config_dir,
            (char *)"--quiet",
            NULL
        };

        execve(ERHAI_FACE_BIN, argv, clean_env);
        _exit(127);
    }

    /* Parent: wait with bounded timeout */
    int waited_ms = 0;
    const int step_ms = 50;
    int status = 0;
    while (waited_ms < ERHAI_FACE_TIMEOUT_MS) {
        pid_t r = waitpid(pid, &status, WNOHANG);
        if (r == pid) {
            if (WIFEXITED(status)) {
                return WEXITSTATUS(status);
            }
            return -1;
        }
        if (r < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        struct timespec ts = { 0, step_ms * 1000000L };
        nanosleep(&ts, NULL);
        waited_ms += step_ms;
    }

    kill(pid, SIGKILL);
    (void)waitpid(pid, &status, 0);
    return -2; /* timeout */
}

PAM_EXTERN int pam_sm_authenticate(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)argc;
    (void)argv;

    if (is_ssh_session()) {
        return PAM_IGNORE;
    }
    if (!isatty(STDIN_FILENO)) {
        return PAM_IGNORE;
    }
    if (!verify_binary_safe(ERHAI_FACE_BIN)) {
        return PAM_IGNORE;
    }

    const char *username = NULL;
    if (pam_get_user(pamh, &username, NULL) != PAM_SUCCESS || !username || username[0] == '\0') {
        return PAM_IGNORE;
    }

    struct passwd *pw = getpwnam(username);
    if (!pw || !pw->pw_dir || pw->pw_dir[0] == '\0') {
        return PAM_IGNORE;
    }

    char config_dir[PATH_MAX];
    if (!user_has_active_templates(pw, config_dir, sizeof(config_dir))) {
        return PAM_IGNORE;
    }

    send_pam_info(pamh, flags, "[erhai-face] 正在识别人脸...");
    int rc = run_verify_as_user(pw, config_dir);
    if (rc == 0) {
        send_pam_info(pamh, flags, "[erhai-face] 人脸验证通过");
        return PAM_SUCCESS;
    }

    return PAM_IGNORE;
}

PAM_EXTERN int pam_sm_setcred(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_SUCCESS;
}

PAM_EXTERN int pam_sm_acct_mgmt(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_IGNORE;
}

PAM_EXTERN int pam_sm_open_session(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_SUCCESS;
}

PAM_EXTERN int pam_sm_close_session(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_SUCCESS;
}

PAM_EXTERN int pam_sm_chauthtok(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh; (void)flags; (void)argc; (void)argv;
    return PAM_IGNORE;
}
