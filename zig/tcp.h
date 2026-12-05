// Linux tcp_info begins with bitfields. Export the UAPI layout as constants so
// Zig can read the four complete u32 counters without duplicating that layout.
#include <netinet/tcp.h>
#include <stddef.h>
enum {
    PICO_TCP_INFO_LEN = sizeof(struct tcp_info),
    PICO_TCP_RTT = offsetof(struct tcp_info, tcpi_rtt),
    PICO_TCP_UNACKED = offsetof(struct tcp_info, tcpi_unacked),
    PICO_TCP_CWND = offsetof(struct tcp_info, tcpi_snd_cwnd),
    PICO_TCP_RETRANS = offsetof(struct tcp_info, tcpi_total_retrans)
};
#include <pthread.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <unistd.h>
