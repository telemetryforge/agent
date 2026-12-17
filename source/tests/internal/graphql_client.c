/* -*- Mode: C; tab-width: 4; indent-tabs-mode: nil; c-basic-offset: 4 -*- */

#include <fluent-bit/flb_info.h>
#include <fluent-bit/flb_config.h>
#include <fluent-bit/flb_graphql_client.h>
#include <fluent-bit/flb_mem.h>
#include <fluent-bit/flb_upstream.h>
#include <fluent-bit/tls/flb_tls.h>

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>

#include "flb_tests_internal.h"

#define DUMMY_TOKEN           "dummy-token"
#define CAPTURE_SIZE          16384
#define TLS_HANDSHAKE_RECORD  0x16

#define TUNNEL_OK "HTTP/1.1 200 Connection Established\r\n\r\n"
#define TUNNEL_REFUSED "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"
#define UPDATE_OK                                                       \
    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"             \
    "Content-Length: 29\r\n\r\n{\"data\":{\"updateAgent\":true}}"

/* Plain TCP server for one client: records what it receives */
struct capture_server {
    int listen_fd;
    int port;
    pthread_t thread;
    const char *reply;             /* sent once, after the first full request */
    int accepted;
    char first[CAPTURE_SIZE];      /* bytes received before the reply */
    size_t first_len;
    char rest[CAPTURE_SIZE];       /* bytes received after the reply */
    size_t rest_len;
};

static int request_complete(struct capture_server *server)
{
    char *body;
    char *length;

    /* Anything that is not HTTP is complete as soon as it arrives */
    if (server->first[0] == TLS_HANDSHAKE_RECORD) {
        return FLB_TRUE;
    }

    body = strstr(server->first, "\r\n\r\n");
    if (body == NULL) {
        return FLB_FALSE;
    }

    length = strstr(server->first, "Content-Length: ");
    if (length == NULL || length > body) {
        return FLB_TRUE;
    }

    return strlen(body + 4) >= (size_t) atoi(length + 16);
}

static void *capture_server_run(void *data)
{
    int fd;
    ssize_t bytes;
    struct timeval timeout = {5, 0};
    struct capture_server *server = data;

    fd = accept(server->listen_fd, NULL, NULL);
    if (fd < 0) {
        return NULL;
    }
    server->accepted = FLB_TRUE;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));

    while (server->first_len < CAPTURE_SIZE - 1) {
        bytes = recv(fd, server->first + server->first_len,
                     CAPTURE_SIZE - 1 - server->first_len, 0);
        if (bytes <= 0) {
            break;
        }
        server->first_len += bytes;
        if (request_complete(server)) {
            break;
        }
    }

    if (server->reply != NULL && server->first_len > 0) {
        /* flb_config_init() ignores SIGPIPE; macOS may lack MSG_NOSIGNAL */
        send(fd, server->reply, strlen(server->reply), 0);

        bytes = recv(fd, server->rest, CAPTURE_SIZE - 1, 0);
        if (bytes > 0) {
            server->rest_len = bytes;
        }
    }

    close(fd);
    return NULL;
}

static int capture_server_start(struct capture_server *server, const char *reply)
{
    struct sockaddr_in addr;
    socklen_t len = sizeof(addr);

    memset(server, 0, sizeof(struct capture_server));
    server->reply = reply;

    server->listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (server->listen_fd < 0) {
        return -1;
    }

    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (bind(server->listen_fd, (struct sockaddr *) &addr, sizeof(addr)) != 0 ||
        listen(server->listen_fd, 1) != 0 ||
        getsockname(server->listen_fd, (struct sockaddr *) &addr, &len) != 0) {
        close(server->listen_fd);
        return -1;
    }
    server->port = ntohs(addr.sin_port);

    if (pthread_create(&server->thread, NULL, capture_server_run, server) != 0) {
        close(server->listen_fd);
        return -1;
    }

    return 0;
}

static void capture_server_stop(struct capture_server *server)
{
    /* Wakes up accept() when no client ever connected */
    shutdown(server->listen_fd, SHUT_RDWR);
    pthread_join(server->thread, NULL);
    close(server->listen_fd);
}

static int send_update(const char *endpoint, const char *proxy, struct flb_tls *tls,
                       struct flb_config *config)
{
    int ret;
    struct flb_graphql_client *client;

    client = flb_graphql_client_create(endpoint, DUMMY_TOKEN, proxy, tls, config);
    TEST_CHECK(client != NULL);
    if (client == NULL) {
        return -1;
    }

    ret = flb_graphql_update_agent(client, "agent-id", "v1.2.3", NULL, NULL, NULL, NULL);
    flb_graphql_client_destroy(client);

    return ret;
}

static struct flb_tls *create_tls()
{
    struct flb_tls *tls;

    tls = flb_tls_create(FLB_TLS_CLIENT_MODE, FLB_TRUE, 0,
                         NULL, NULL, NULL, NULL, NULL, NULL);
    TEST_CHECK(tls != NULL);

    return tls;
}

static struct flb_config *create_config()
{
    struct flb_config *config;

    flb_upstream_init();
    config = flb_config_init();
    TEST_CHECK(config != NULL);

    /* Ignore any proxy set in the environment of the test run */
    config->http_proxy = NULL;

    return config;
}

/* https:// without a TLS context must never produce a usable client */
static void test_https_without_tls_is_refused(void)
{
    struct flb_config *config = create_config();

    TEST_CHECK(flb_graphql_client_create("https://127.0.0.1:1/graphql", DUMMY_TOKEN,
                                         NULL, NULL, config) == NULL);
    TEST_CHECK(flb_graphql_client_create("https://127.0.0.1:1/graphql", DUMMY_TOKEN,
                                         "http://127.0.0.1:1", NULL, config) == NULL);

    flb_config_exit(config);
}

static void test_https_starts_with_tls_handshake(void)
{
    char url[64];
    struct capture_server server;
    struct flb_config *config = create_config();
    struct flb_tls *tls = create_tls();

    TEST_ASSERT(capture_server_start(&server, NULL) == 0);
    snprintf(url, sizeof(url), "https://127.0.0.1:%d/graphql", server.port);

    TEST_CHECK(send_update(url, NULL, tls, config) != 0);
    capture_server_stop(&server);

    TEST_CHECK(server.first_len > 0);
    TEST_CHECK(server.first[0] == TLS_HANDSHAKE_RECORD);
    TEST_MSG("first byte: 0x%02x", (unsigned char) server.first[0]);

    flb_tls_destroy(tls);
    flb_config_exit(config);
}

static void test_https_proxy_tunnels_tls(void)
{
    char proxy[64];
    struct capture_server server;
    struct flb_config *config = create_config();
    struct flb_tls *tls = create_tls();

    TEST_ASSERT(capture_server_start(&server, TUNNEL_OK) == 0);
    snprintf(proxy, sizeof(proxy), "http://127.0.0.1:%d", server.port);

    TEST_CHECK(send_update("https://manager.example.test/graphql", proxy, tls, config) != 0);
    capture_server_stop(&server);

    TEST_CHECK(strncmp(server.first, "CONNECT manager.example.test:443 ", 33) == 0);
    TEST_MSG("request: %s", server.first);
    TEST_CHECK(strstr(server.first, DUMMY_TOKEN) == NULL);
    TEST_CHECK(server.rest_len > 0);
    TEST_CHECK(server.rest[0] == TLS_HANDSHAKE_RECORD);
    TEST_MSG("first tunnelled byte: 0x%02x", (unsigned char) server.rest[0]);

    flb_tls_destroy(tls);
    flb_config_exit(config);
}

static void test_https_proxy_refusal_sends_nothing(void)
{
    char proxy[64];
    struct capture_server server;
    struct flb_config *config = create_config();
    struct flb_tls *tls = create_tls();

    TEST_ASSERT(capture_server_start(&server, TUNNEL_REFUSED) == 0);
    snprintf(proxy, sizeof(proxy), "http://127.0.0.1:%d", server.port);

    TEST_CHECK(send_update("https://manager.example.test/graphql", proxy, tls, config) != 0);
    capture_server_stop(&server);

    TEST_CHECK(strncmp(server.first, "CONNECT ", 8) == 0);
    TEST_CHECK(strstr(server.first, DUMMY_TOKEN) == NULL);
    TEST_CHECK(server.rest_len == 0);

    flb_tls_destroy(tls);
    flb_config_exit(config);
}

/* The proxy option takes priority over HTTP_PROXY */
static void test_proxy_option_overrides_environment(void)
{
    char proxy[64];
    struct capture_server server;
    struct flb_config *config = create_config();
    struct flb_tls *tls = create_tls();

    TEST_ASSERT(capture_server_start(&server, TUNNEL_REFUSED) == 0);
    snprintf(proxy, sizeof(proxy), "http://127.0.0.1:%d", server.port);

    config->http_proxy = "http://user:secret@127.0.0.1:1";
    TEST_CHECK(send_update("https://manager.example.test/graphql", proxy, tls, config) != 0);
    config->http_proxy = NULL;
    capture_server_stop(&server);

    TEST_CHECK(strncmp(server.first, "CONNECT manager.example.test:443 ", 33) == 0);
    TEST_CHECK(strstr(server.first, "Proxy-Authorization") == NULL);

    flb_tls_destroy(tls);
    flb_config_exit(config);
}

static void test_http_proxy_names_the_destination(void)
{
    char proxy[64];
    struct capture_server server;
    struct flb_config *config = create_config();

    TEST_ASSERT(capture_server_start(&server, UPDATE_OK) == 0);
    snprintf(proxy, sizeof(proxy), "http://127.0.0.1:%d", server.port);

    TEST_CHECK(send_update("http://manager.example.test:8081/graphql", proxy,
                           NULL, config) == 0);
    capture_server_stop(&server);

    TEST_CHECK(strncmp(server.first, "POST http://manager.example.test:8081/graphql ", 46) == 0);
    TEST_MSG("request: %s", server.first);

    flb_config_exit(config);
}

static void test_update_agent_sends_version(void)
{
    char url[64];
    struct capture_server server;
    struct flb_config *config = create_config();

    TEST_ASSERT(capture_server_start(&server, UPDATE_OK) == 0);
    snprintf(url, sizeof(url), "http://127.0.0.1:%d/graphql", server.port);

    TEST_CHECK(send_update(url, NULL, NULL, config) == 0);
    capture_server_stop(&server);

    TEST_CHECK(strncmp(server.first, "POST /graphql ", 14) == 0);
    TEST_CHECK(strstr(server.first, "\"agentID\":\"agent-id\"") != NULL);
    TEST_CHECK(strstr(server.first, "\"version\":\"v1.2.3\"") != NULL);
    TEST_MSG("request: %s", server.first);

    flb_config_exit(config);
}

TEST_LIST = {
    {"https_without_tls_is_refused", test_https_without_tls_is_refused},
    {"https_starts_with_tls_handshake", test_https_starts_with_tls_handshake},
    {"https_proxy_tunnels_tls", test_https_proxy_tunnels_tls},
    {"https_proxy_refusal_sends_nothing", test_https_proxy_refusal_sends_nothing},
    {"proxy_option_overrides_environment", test_proxy_option_overrides_environment},
    {"http_proxy_names_the_destination", test_http_proxy_names_the_destination},
    {"update_agent_sends_version", test_update_agent_sends_version},
    {0}
};
