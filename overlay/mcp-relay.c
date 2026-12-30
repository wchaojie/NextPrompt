// macOS 标准流转发器。每个宿主仍持有自己的管道，只有共享后台加载 Node 和 MCP SDK。
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

// 只连接当前用户的私有本地套接字，不使用网络端口。
static int dial(const char *path) {
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    if (strlcpy(addr.sun_path, path, sizeof(addr.sun_path)) >= sizeof(addr.sun_path)) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    uid_t uid;
    gid_t gid;
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0 &&
        getpeereid(fd, &uid, &gid) == 0 && uid == geteuid()) return fd;
    close(fd);
    return -1;
}

// 脱离首个宿主的进程组及标准流，避免首个窗口退出时连带关闭其他会话。
static void launch(char **args, const char *path) {
    if (fork() != 0) {
        signal(SIGCHLD, SIG_IGN);
        return;
    }
    if (setsid() < 0) _exit(1);
    int nullfd = open("/dev/null", O_RDWR);
    if (nullfd < 0) _exit(1);
    for (int i = 0; i < 3; ++i) if (dup2(nullfd, i) < 0) _exit(1);
    close(nullfd);
    unsetenv("NP_RELAY_HEADER");
    execl(args[1], args[1], args[2], "--np-shared", path, args[3], NULL);
    _exit(1);
}

// 连接时串行选主。锁中只保存随机端点编号，后台异常退出时不会误删或复用旧套接字。
static int acquire(char **args) {
    int lock = open(args[4], O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (lock < 0) return -1;
    struct stat st;
    if (fstat(lock, &st) || !S_ISREG(st.st_mode) || st.st_uid != geteuid() || st.st_nlink != 1) {
        close(lock);
        return -1;
    }
    for (int i = 0; flock(lock, LOCK_EX | LOCK_NB) != 0; ++i) {
        if (errno != EWOULDBLOCK || i >= 250) { close(lock); return -1; }
        usleep(10000);
    }
    unsigned long long token;
    char path[sizeof(((struct sockaddr_un *)0)->sun_path)];
    int fd = -1;
    if (pread(lock, &token, sizeof(token), 0) == sizeof(token)) {
        snprintf(path, sizeof(path), "%s.%016llx", args[4], token);
        fd = dial(path);
    }
    if (fd < 0) {
        arc4random_buf(&token, sizeof(token));
        if (snprintf(path, sizeof(path), "%s.%016llx", args[4], token) < (int)sizeof(path) &&
            pwrite(lock, &token, sizeof(token), 0) == sizeof(token)) {
            launch(args, path);
            for (int i = 0; i < 200 && fd < 0; ++i) {
                usleep(10000);
                fd = dial(path);
            }
        }
    }
    close(lock);
    return fd;
}

struct buffer { char bytes[16384]; size_t start, end; };

// 每个方向独立施加背压，读写分片不会丢字节。返回零表示对端正常关闭。
static int transfer(int from, int to, struct buffer *buf) {
    ssize_t n;
    if (buf->start == buf->end) {
        n = read(from, buf->bytes, sizeof(buf->bytes));
        if (n == 0) return 0;
        if (n > 0) { buf->start = 0; buf->end = (size_t)n; }
    } else {
        n = write(to, buf->bytes + buf->start, buf->end - buf->start);
        if (n > 0) buf->start += (size_t)n;
    }
    return n < 0 && errno != EINTR && errno != EAGAIN ? -1 : 1;
}

// 上行 EOF 后半关闭，保留最后一条请求的响应；后台断开时绝不重发已提交的工具调用。
static int relay(int fd) {
    struct buffer up = {0}, down = {0};
    int reading = 1;
    for (;;) {
        int send = up.start != up.end, flush = down.start != down.end;
        struct pollfd p[2] = {
            {reading ? (send ? fd : 0) : -1, send ? POLLOUT : POLLIN, 0},
            {flush ? 1 : fd, flush ? POLLOUT : POLLIN, 0}
        };
        if (poll(p, 2, reading ? -1 : 5000) < 0) {
            if (errno == EINTR) continue;
            return 1;
        }
        if (!p[0].revents && !p[1].revents) return 0;
        if (p[1].revents && transfer(fd, 1, &down) <= 0) return 0;
        if (p[0].revents) {
            int result = transfer(0, fd, &up);
            if (result < 0) return 1;
            if (!result) { shutdown(fd, SHUT_WR); reading = 0; }
        }
    }
}

// 只在读取任何业务字节前允许回退。首行包含该连接所需的环境值，不进入参数、文件或日志。
int main(int argc, char **argv) {
    const char *header = getenv("NP_RELAY_HEADER");
    if (argc != 5 || !header) return 1;
    int fd = acquire(argv);
    if (fd < 0) {
        execl(argv[1], argv[1], argv[2], "--np-direct", argv[3], NULL);
        return 1;
    }
    signal(SIGPIPE, SIG_IGN);
    struct timeval timeout = { .tv_sec = 2 };
    if (setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout))) return 1;
    size_t remaining = strlen(header);
    while (remaining) {
        ssize_t n = write(fd, header, remaining);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return 1;
        remaining -= (size_t)n;
        header += n;
    }
    for (int i = 0; i < 3; ++i) {
        int target = i == 2 ? fd : i;
        int flags = fcntl(target, F_GETFL);
        if (flags < 0 || fcntl(target, F_SETFL, flags | O_NONBLOCK) < 0) return 1;
    }
    return relay(fd);
}
