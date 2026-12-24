/* -*- Mode: C; tab-width: 4; indent-tabs-mode: nil; c-basic-offset: 4 -*- */

#include <fluent-bit/flb_info.h>
#include <fluent-bit/flb_mem.h>
#include <fluent-bit/flb_engine.h>
#include <fluent-bit/flb_ring_buffer.h>
#include <fluent-bit/flb_event_loop.h>
#include <fluent-bit/flb_bucket_queue.h>
#include <fluent-bit/flb_config.h>
#include <fluent-bit/flb_input.h>

#include "flb_tests_internal.h"

struct check {
    char *buf_a;
    char *buf_b;
};

struct check checks[] = {
    {"a1", "a2"},
    {"b1", "b2"},
    {"c1", "c2"},
    {"d1", "d2"},
    {"e1", "e2"},
};

static void test_basic()
{
    int i;
    int ret;
    int elements;
    struct check *c;
    struct check *tmp;
    struct flb_ring_buffer *rb;

    elements = sizeof(checks) / sizeof(struct check);

    rb = flb_ring_buffer_create(sizeof(struct check *) * elements);
    TEST_CHECK(rb != NULL);
    if (!rb) {
        exit(EXIT_FAILURE);
    }

    for (i = 0; i < elements; i++) {
        c = &checks[i];
        ret = flb_ring_buffer_write(rb, (void *) &c, sizeof(c));
        TEST_CHECK(ret == 0);
    }

    /* try to write another record, it must fail */
    tmp = c;
    ret = flb_ring_buffer_write(rb, (void *) &tmp, sizeof(tmp));
    TEST_CHECK(ret == -1);

    c = NULL;

    /* consume one entry */
    ret = flb_ring_buffer_read(rb, (void *) &c, sizeof(c));
    TEST_CHECK(ret == 0);

    /* the consumed entry must be equal to the first one */
    c = &checks[0];
    TEST_CHECK(strcmp(c->buf_a, "a1") == 0 && strcmp(c->buf_b, "a2") ==0);

    /* try 'again' to write 'c2', it should succeed */
    ret = flb_ring_buffer_write(rb, (void *) &tmp, sizeof(tmp));
    TEST_CHECK(ret == 0);

    flb_ring_buffer_destroy(rb);
}

static void test_smart_flush()
{
    int i;
    int ret;
    int n_events;
    int elements;
    size_t slots;
    uint64_t window;
    struct check *c;
    struct check *tmp;
    int flush_event_detected;
	char signal_buffer[512];
    struct mk_event *event;
    struct mk_event_loop *evl;
    struct flb_ring_buffer *rb;
    struct flb_bucket_queue *bktq;

#ifdef _WIN32
    WSADATA wsa_data;
    WSAStartup(0x0201, &wsa_data);
#endif

    evl = mk_event_loop_create(100);
    TEST_CHECK(evl != NULL);
    if (!evl) {
        exit(EXIT_FAILURE);
    }

    bktq = flb_bucket_queue_create(10);
    TEST_CHECK(bktq != NULL);
    if (!bktq) {
        exit(EXIT_FAILURE);
    }

    elements = sizeof(checks) / sizeof(struct check);
    slots = elements * 2;
    window = (((double) (elements + 1)) / slots) * 100;

    /* The slot count was chosen to trigger the flush request
     * after writing the predefined elements + 1
     */

    rb = flb_ring_buffer_create(sizeof(struct check *) * slots);
    TEST_CHECK(rb != NULL);
    if (!rb) {
        exit(EXIT_FAILURE);
    }

    ret = flb_ring_buffer_add_event_loop(rb, evl, window);
    TEST_CHECK(ret == 0);
    if (ret) {
        exit(EXIT_FAILURE);
    }

    for (i = 0; i < elements; i++) {
        c = &checks[i];
        ret = flb_ring_buffer_write(rb, (void *) &c, sizeof(c));
        TEST_CHECK(ret == 0);

        n_events = mk_event_wait_2(evl, 0);
        TEST_CHECK(n_events == 0);
    }

    /* write another record, a signal must be produced */
    ret = flb_ring_buffer_write(rb, (void *) &tmp, sizeof(tmp));
    TEST_CHECK(ret == 0);

    n_events = mk_event_wait_2(evl, 0);
    TEST_CHECK(n_events == 1);

    flush_event_detected = FLB_FALSE;
    flb_event_priority_live_foreach(event, bktq, evl, 10) {
        if(event->type == FLB_ENGINE_EV_THREAD_INPUT) {
            flb_pipe_r(event->fd, signal_buffer, sizeof(signal_buffer));

		    flush_event_detected = FLB_TRUE;
        }
    }

    TEST_CHECK(flush_event_detected == FLB_TRUE);

    /* write another record, a signal must not be produced because the previous one
     * was not acknowledged by setting `flush_pending` to `FLB_FALSE`
     */
    ret = flb_ring_buffer_write(rb, (void *) &tmp, sizeof(tmp));
    TEST_CHECK(ret == 0);

    n_events = mk_event_wait_2(evl, 0);
    TEST_CHECK(n_events == 0);

    flb_ring_buffer_destroy(rb);
    flb_bucket_queue_destroy(bktq);
    mk_event_loop_destroy(evl);
}
#ifdef FLB_TEST_RING_BUFFER_WRAP_MUTEX
#include <errno.h>
#include <pthread.h>

/* The test binary is linked with --wrap=pthread_mutex_init */
int __real_pthread_mutex_init(pthread_mutex_t *mutex,
                              const pthread_mutexattr_t *attr);

static int wrap_fail_mutex_init = FLB_FALSE;

int __wrap_pthread_mutex_init(pthread_mutex_t *mutex,
                              const pthread_mutexattr_t *attr)
{
    if (wrap_fail_mutex_init) {
        wrap_fail_mutex_init = FLB_FALSE;
        return EAGAIN;
    }

    return __real_pthread_mutex_init(mutex, attr);
}

/* A lock that cannot be initialized must fail the ring buffer creation */
static void test_mutex_init_failure()
{
    struct flb_ring_buffer *rb;

    wrap_fail_mutex_init = FLB_TRUE;
    rb = flb_ring_buffer_create(1024);
    wrap_fail_mutex_init = FLB_FALSE;

    if (!TEST_CHECK(rb == NULL)) {
        TEST_MSG("ring buffer created with an uninitialized lock");
        flb_ring_buffer_destroy(rb);
    }
}

/*
 * A thread.ring_buffer.capacity whose ring buffer cannot be created must
 * fail and keep the input's current ring buffer and size.
 */
static void test_input_capacity_failure_keeps_buffer()
{
    int ret;
    size_t size;
    struct flb_config *config;
    struct flb_input_instance *ins;
    struct flb_ring_buffer *rb;

    config = flb_config_init();
    if (!TEST_CHECK(config != NULL)) {
        return;
    }

    ins = flb_input_new(config, "dummy", NULL, FLB_TRUE);
    if (!TEST_CHECK(ins != NULL)) {
        flb_config_exit(config);
        return;
    }
    if (!TEST_CHECK(ins->rb != NULL)) {
        flb_input_instance_destroy(ins);
        flb_config_exit(config);
        return;
    }
    rb = ins->rb;
    size = ins->ring_buffer_size;

    wrap_fail_mutex_init = FLB_TRUE;
    ret = flb_input_set_property(ins, "thread.ring_buffer.capacity", "2048");
    wrap_fail_mutex_init = FLB_FALSE;

    TEST_CHECK(ret == -1);
    if (!TEST_CHECK(ins->rb == rb)) {
        TEST_MSG("the ring buffer was dropped: %p", (void *) ins->rb);
    }
    TEST_CHECK(ins->ring_buffer_size == size);

    /* the same property succeeds once the lock can be initialized */
    ret = flb_input_set_property(ins, "thread.ring_buffer.capacity", "2048");
    TEST_CHECK(ret == 0);
    TEST_CHECK(ins->rb != NULL);
    TEST_CHECK(ins->ring_buffer_size == 2048 * sizeof(void *));

    flb_input_instance_destroy(ins);
    flb_config_exit(config);
}
#endif

TEST_LIST = {
    { "basic",       test_basic},
    { "smart_flush", test_smart_flush},
#ifdef FLB_TEST_RING_BUFFER_WRAP_MUTEX
    { "mutex_init_failure", test_mutex_init_failure},
    { "input_capacity_failure_keeps_buffer",
      test_input_capacity_failure_keeps_buffer},
#endif
    { 0 }
};
