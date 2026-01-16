#include <arpa/inet.h>
#include <errno.h>
#include <getopt.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

struct impair_state {
    uint64_t delay_ms;
    uint64_t delay_interval_ms;
    uint64_t corrupt_interval_ms;
    uint64_t corrupt_every_bytes;
    uint64_t drop_after_ms;
    uint64_t drop_duration_ms;
    uint64_t skip_bytes;
    uint64_t chunk_size;
    uint64_t corrupt_offset;
    int corrupt_offset_set;
    unsigned int xor_mask;
    uint64_t total_bytes;
    uint64_t next_byte_corrupt;
    uint64_t next_time_corrupt;
    uint64_t next_delay;
    uint64_t time_corrupt_count;
    uint64_t drop_start_ns;
    uint64_t drop_end_ns;
};

static void usage(FILE *out) {
    fprintf(out,
        "usage: udpcast-impair [options]\n"
        "\n"
        "Stream/UDP filter to inject delays and single-byte corruption.\n"
        "\n"
        "options:\n"
        "  --delay-ms N              delay duration in milliseconds\n"
        "  --delay-interval-ms N     apply delay every N milliseconds\n"
        "  --corrupt-interval-ms N   corrupt one byte every N milliseconds\n"
        "  --corrupt-every-bytes N   corrupt one byte every N bytes\n"
        "  --drop-after-ms N         start dropping data after N milliseconds\n"
        "  --drop-duration-ms N      drop all data for N milliseconds\n"
        "  --corrupt-offset N        byte index in chunk to corrupt\n"
        "  --chunk-size N            read/write chunk size in bytes (default 65536)\n"
        "  --skip-bytes N            don't corrupt until N bytes have passed\n"
        "  --xor-mask N              XOR mask for corruption byte (default 0x01)\n"
        "  --udp-listen HOST:PORT    receive UDP datagrams at HOST:PORT\n"
        "  --udp-forward HOST:PORT   forward UDP datagrams to HOST:PORT\n"
        "  --udp-source HOST:PORT    bind UDP forwarding socket to HOST:PORT\n"
        "  -h, --help                show this help\n"
    );
}

static uint64_t now_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        perror("clock_gettime");
        exit(1);
    }
    return ((uint64_t)ts.tv_sec * 1000000000ULL) + (uint64_t)ts.tv_nsec;
}

static void sleep_ms(uint64_t ms) {
    struct timespec ts;
    ts.tv_sec = (time_t)(ms / 1000ULL);
    ts.tv_nsec = (long)((ms % 1000ULL) * 1000000ULL);
    while (nanosleep(&ts, &ts) != 0) {
        if (errno != EINTR) {
            perror("nanosleep");
            exit(1);
        }
    }
}

static ssize_t write_full(int fd, const unsigned char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        off += (size_t)n;
    }
    return (ssize_t)off;
}

static void init_state(struct impair_state *st) {
    uint64_t now = now_ns();
    st->total_bytes = 0;
    st->next_byte_corrupt = st->corrupt_every_bytes ? st->corrupt_every_bytes : 0;
    st->next_time_corrupt = st->corrupt_interval_ms ?
        now + st->corrupt_interval_ms * 1000000ULL : 0;
    st->next_delay = st->delay_interval_ms ?
        now + st->delay_interval_ms * 1000000ULL : 0;
    st->time_corrupt_count = 0;
    if (st->drop_duration_ms > 0) {
        st->drop_start_ns = now + st->drop_after_ms * 1000000ULL;
        st->drop_end_ns = st->drop_start_ns + st->drop_duration_ms * 1000000ULL;
    } else {
        st->drop_start_ns = 0;
        st->drop_end_ns = 0;
    }
}

static int drop_active(const struct impair_state *st, uint64_t now) {
    if (st->drop_duration_ms == 0)
        return 0;
    return now >= st->drop_start_ns && now < st->drop_end_ns;
}

static int process_buffer(struct impair_state *st, unsigned char *buf, size_t n) {
    uint64_t now = now_ns();

    if (drop_active(st, now)) {
        st->total_bytes += (uint64_t)n;
        return 1;
    }

    if (st->delay_interval_ms && st->delay_ms) {
        while (now >= st->next_delay) {
            sleep_ms(st->delay_ms);
            st->next_delay += st->delay_interval_ms * 1000000ULL;
            now = now_ns();
        }
    }

    if (drop_active(st, now)) {
        st->total_bytes += (uint64_t)n;
        return 1;
    }

    if (st->corrupt_every_bytes) {
        while (st->next_byte_corrupt < st->total_bytes + (uint64_t)n) {
            if (st->next_byte_corrupt >= st->skip_bytes) {
                uint64_t idx = st->next_byte_corrupt - st->total_bytes;
                if (st->corrupt_offset_set && st->corrupt_offset < (uint64_t)n)
                    idx = st->corrupt_offset;
                buf[idx] ^= (unsigned char)st->xor_mask;
            }
            st->next_byte_corrupt += st->corrupt_every_bytes;
            if (st->corrupt_offset_set && st->corrupt_offset < (uint64_t)n)
                break;
        }
    }

    if (st->corrupt_interval_ms) {
        while (now >= st->next_time_corrupt) {
            if (st->total_bytes >= st->skip_bytes && n > 0) {
                uint64_t idx = st->time_corrupt_count % (uint64_t)n;
                if (st->corrupt_offset_set && st->corrupt_offset < (uint64_t)n)
                    idx = st->corrupt_offset;
                buf[idx] ^= (unsigned char)st->xor_mask;
                st->time_corrupt_count++;
            }
            st->next_time_corrupt += st->corrupt_interval_ms * 1000000ULL;
            if (st->corrupt_offset_set && st->corrupt_offset < (uint64_t)n)
                break;
        }
    }

    st->total_bytes += (uint64_t)n;
    return 0;
}

static int parse_ipv4_addr(const char *arg, struct sockaddr_in *out) {
    char *dup = strdup(arg);
    if (!dup)
        return -1;

    char *colon = strrchr(dup, ':');
    if (!colon) {
        free(dup);
        return -1;
    }
    *colon = '\0';

    const char *host = dup;
    const char *port_str = colon + 1;
    unsigned long port = strtoul(port_str, NULL, 0);
    if (port == 0 || port > 65535) {
        free(dup);
        return -1;
    }

    memset(out, 0, sizeof(*out));
    out->sin_family = AF_INET;
    out->sin_port = htons((uint16_t)port);

    if (host[0] == '\0' || strcmp(host, "*") == 0) {
        out->sin_addr.s_addr = htonl(INADDR_ANY);
    } else if (!inet_aton(host, &out->sin_addr)) {
        free(dup);
        return -1;
    }

    free(dup);
    return 0;
}

static int run_stream_mode(struct impair_state *st) {
    unsigned char *buf = malloc((size_t)st->chunk_size);
    if (!buf) {
        perror("malloc");
        return 1;
    }

    init_state(st);

    for (;;) {
        ssize_t n = read(STDIN_FILENO, buf, (size_t)st->chunk_size);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            perror("read");
            free(buf);
            return 1;
        }
        if (n == 0)
            break;

        if (process_buffer(st, buf, (size_t)n)) {
            continue;
        }

        if (write_full(STDOUT_FILENO, buf, (size_t)n) < 0) {
            perror("write");
            free(buf);
            return 1;
        }
    }

    free(buf);
    return 0;
}

static int run_udp_mode(struct impair_state *st,
                        struct sockaddr_in *listen_addr,
                        struct sockaddr_in *forward_addr,
                        struct sockaddr_in *source_addr,
                        int have_source) {
    int recv_fd = -1;
    int send_fd = -1;
    unsigned char *buf = NULL;
    int yes = 1;

    buf = malloc((size_t)st->chunk_size);
    if (!buf) {
        perror("malloc");
        return 1;
    }

    recv_fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (recv_fd < 0) {
        perror("socket");
        free(buf);
        return 1;
    }
    setsockopt(recv_fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    if (bind(recv_fd, (struct sockaddr *)listen_addr, sizeof(*listen_addr)) < 0) {
        perror("bind");
        close(recv_fd);
        free(buf);
        return 1;
    }

    if (have_source) {
        send_fd = socket(AF_INET, SOCK_DGRAM, 0);
        if (send_fd < 0) {
            perror("socket");
            close(recv_fd);
            free(buf);
            return 1;
        }
        setsockopt(send_fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
        if (bind(send_fd, (struct sockaddr *)source_addr, sizeof(*source_addr)) < 0) {
            perror("bind");
            close(send_fd);
            close(recv_fd);
            free(buf);
            return 1;
        }
    } else {
        send_fd = recv_fd;
    }

    init_state(st);

    for (;;) {
        ssize_t n = recvfrom(recv_fd, buf, (size_t)st->chunk_size, 0, NULL, NULL);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            perror("recvfrom");
            break;
        }

        if (process_buffer(st, buf, (size_t)n)) {
            continue;
        }

        if (sendto(send_fd, buf, (size_t)n, 0,
                   (struct sockaddr *)forward_addr, sizeof(*forward_addr)) < 0) {
            perror("sendto");
            break;
        }
    }

    if (send_fd != -1 && send_fd != recv_fd)
        close(send_fd);
    if (recv_fd != -1)
        close(recv_fd);
    free(buf);
    return 1;
}

int main(int argc, char **argv) {
    struct impair_state st;
    struct sockaddr_in udp_listen;
    struct sockaddr_in udp_forward;
    struct sockaddr_in udp_source;
    int have_udp_listen = 0;
    int have_udp_forward = 0;
    int have_udp_source = 0;

    memset(&st, 0, sizeof(st));
    st.chunk_size = 65536;
    st.xor_mask = 0x01;

    static struct option long_opts[] = {
        {"delay-ms", 1, NULL, 1},
        {"delay-interval-ms", 1, NULL, 2},
        {"corrupt-interval-ms", 1, NULL, 3},
        {"corrupt-every-bytes", 1, NULL, 4},
        {"drop-after-ms", 1, NULL, 12},
        {"drop-duration-ms", 1, NULL, 13},
        {"corrupt-offset", 1, NULL, 5},
        {"chunk-size", 1, NULL, 6},
        {"skip-bytes", 1, NULL, 7},
        {"xor-mask", 1, NULL, 8},
        {"udp-listen", 1, NULL, 9},
        {"udp-forward", 1, NULL, 10},
        {"udp-source", 1, NULL, 11},
        {"help", 0, NULL, 'h'},
        {0, 0, 0, 0}
    };

    int opt;
    while ((opt = getopt_long(argc, argv, "h", long_opts, NULL)) != -1) {
        switch (opt) {
            case 1:
                st.delay_ms = strtoull(optarg, NULL, 0);
                break;
            case 2:
                st.delay_interval_ms = strtoull(optarg, NULL, 0);
                break;
            case 3:
                st.corrupt_interval_ms = strtoull(optarg, NULL, 0);
                break;
            case 4:
                st.corrupt_every_bytes = strtoull(optarg, NULL, 0);
                break;
            case 12:
                st.drop_after_ms = strtoull(optarg, NULL, 0);
                break;
            case 13:
                st.drop_duration_ms = strtoull(optarg, NULL, 0);
                break;
            case 5:
                st.corrupt_offset = strtoull(optarg, NULL, 0);
                st.corrupt_offset_set = 1;
                break;
            case 6:
                st.chunk_size = strtoull(optarg, NULL, 0);
                break;
            case 7:
                st.skip_bytes = strtoull(optarg, NULL, 0);
                break;
            case 8:
                st.xor_mask = (unsigned int)strtoul(optarg, NULL, 0);
                break;
            case 9:
                if (parse_ipv4_addr(optarg, &udp_listen) != 0) {
                    fprintf(stderr, "bad udp-listen address: %s\n", optarg);
                    return 2;
                }
                have_udp_listen = 1;
                break;
            case 10:
                if (parse_ipv4_addr(optarg, &udp_forward) != 0) {
                    fprintf(stderr, "bad udp-forward address: %s\n", optarg);
                    return 2;
                }
                have_udp_forward = 1;
                break;
            case 11:
                if (parse_ipv4_addr(optarg, &udp_source) != 0) {
                    fprintf(stderr, "bad udp-source address: %s\n", optarg);
                    return 2;
                }
                have_udp_source = 1;
                break;
            case 'h':
                usage(stdout);
                return 0;
            default:
                usage(stderr);
                return 2;
        }
    }

    if (st.chunk_size == 0) {
        fprintf(stderr, "chunk-size must be > 0\n");
        return 2;
    }

    if (have_udp_listen || have_udp_forward || have_udp_source) {
        if (!have_udp_listen || !have_udp_forward) {
            fprintf(stderr, "udp-listen and udp-forward are required together\n");
            return 2;
        }
        return run_udp_mode(&st, &udp_listen, &udp_forward,
                            &udp_source, have_udp_source);
    }

    return run_stream_mode(&st);
}
