/* -*- Mode: C; tab-width: 4; indent-tabs-mode: nil; c-basic-offset: 4 -*- */

/*  Fluent Bit
 *  ==========
 *  Copyright (C) 2015-2026 The Fluent Bit Authors
 *
 *  Licensed under the Apache License, Version 2.0 (the "License");
 *  you may not use this file except in compliance with the License.
 *  You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 *  Unless required by applicable law or agreed to in writing, software
 *  distributed under the License is distributed on an "AS IS" BASIS,
 *  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 *  See the License for the specific language governing permissions and
 *  limitations under the License.
 */

#include <fluent-bit/flb_lib.h>
#include <fluent-bit/flb_processor.h>
#include <fluent-bit/flb_scheduler.h>
#include <cfl/cfl_kvlist.h>
#include <cfl/cfl_variant.h>
#include <ctraces/ctraces.h>

#include "flb_tests_internal.h"

static void check_sampling_init(const char *type, const char *key, int expected)
{
    struct flb_config *config;
    struct flb_processor *proc;
    struct flb_processor_unit *unit;
    struct flb_processor_instance *ins;
    struct cfl_kvlist *map;
    struct cfl_variant *settings = NULL;

    flb_init_env();
    config = flb_config_init();
    TEST_ASSERT(config != NULL);
    config->evl = mk_event_loop_create(64);
    TEST_ASSERT(config->evl != NULL);
    config->sched = flb_sched_create(config, config->evl);
    TEST_ASSERT(config->sched != NULL);
    flb_sched_ctx_set(config->sched);
    proc = flb_processor_create(config, "sampling", NULL, 0);
    TEST_ASSERT(proc != NULL);
    unit = flb_processor_unit_create(proc, FLB_PROCESSOR_TRACES, "sampling");
    TEST_ASSERT(unit != NULL);
    TEST_ASSERT(flb_processor_unit_set_property_str(unit, "type", type) == 0);
    if (key) {
        map = cfl_kvlist_create();
        TEST_ASSERT(map != NULL);
        TEST_ASSERT(cfl_kvlist_insert_string(map, (char *) key, "invalid") == 0);
        settings = cfl_variant_create_from_kvlist(map);
        TEST_ASSERT(settings != NULL);
        TEST_ASSERT(flb_processor_unit_set_property(unit, "sampling_settings", settings) == 0);
    }

    ins = unit->ctx;
    TEST_CHECK(flb_processor_init(proc) == expected);
    TEST_CHECK((ins->context != NULL) == (expected == FLB_PROCESSOR_SUCCESS));
    flb_processor_destroy(proc);
    cfl_variant_destroy(settings);
    flb_sched_ctx_set(NULL);
    flb_config_exit(config);
}

static void processor_sampling_init(void)
{
    /* Fail during rule validation, then in the backend's boolean conversion. */
    check_sampling_init("probabilistic", "unknown_rule", FLB_PROCESSOR_FAILURE);
    check_sampling_init("tail", "legacy_reconcile", FLB_PROCESSOR_FAILURE);
    check_sampling_init("probabilistic", NULL, FLB_PROCESSOR_SUCCESS);
    check_sampling_init("tail", NULL, FLB_PROCESSOR_SUCCESS);
}

#ifdef FLB_TEST_SAMPLING_WRAP
#include <unistd.h>

/*
 * The test binary is linked with --wrap for these functions: a test can make
 * the instrumentation scope creation fail and check what is released, and
 * reconciled traces are dropped instead of being sent to an input instance.
 */
struct ctrace_instrumentation_scope *__real_ctr_instrumentation_scope_create(
    char *name, char *version, uint32_t dropped_attr_count,
    struct ctrace_attributes *attr);
void __real_ctr_attributes_destroy(struct ctrace_attributes *attr);

static int wrap_fail_scope_create = FLB_FALSE;
static int wrap_scope_create_failures = 0;
static struct ctrace_attributes *wrap_failed_attr = NULL;
static int wrap_failed_attr_destroyed = FLB_FALSE;
static int wrap_dispatched = 0;

struct ctrace_instrumentation_scope *__wrap_ctr_instrumentation_scope_create(
    char *name, char *version, uint32_t dropped_attr_count,
    struct ctrace_attributes *attr)
{
    if (wrap_fail_scope_create) {
        wrap_scope_create_failures++;
        wrap_failed_attr = attr;
        return NULL;
    }

    return __real_ctr_instrumentation_scope_create(name, version,
                                                   dropped_attr_count, attr);
}

void __wrap_ctr_attributes_destroy(struct ctrace_attributes *attr)
{
    if (attr != NULL && attr == wrap_failed_attr) {
        wrap_failed_attr_destroyed = FLB_TRUE;
        wrap_failed_attr = NULL;
    }

    __real_ctr_attributes_destroy(attr);
}

int __wrap_flb_input_trace_append_skip_processor_stages(
    struct flb_input_instance *ins, size_t processor_starting_stage,
    const char *tag, size_t tag_len, struct ctrace *ctr)
{
    (void) ins;
    (void) processor_starting_stage;
    (void) tag;
    (void) tag_len;

    wrap_dispatched++;
    ctr_destroy(ctr);

    return 0;
}

/* A trace with one span, in a scope that has attributes */
static struct ctrace *sampling_test_trace_create()
{
    struct ctrace *ctr;
    struct ctrace_resource_span *resource_span;
    struct ctrace_scope_span *scope_span;
    struct ctrace_instrumentation_scope *scope;
    struct ctrace_attributes *attr;
    struct ctrace_span *span;
    unsigned char trace_id[16] = {1, 2, 3, 4, 5, 6, 7, 8,
                                  9, 10, 11, 12, 13, 14, 15, 16};
    unsigned char span_id[8] = {1, 2, 3, 4, 5, 6, 7, 8};

    ctr = ctr_create(NULL);
    if (!ctr) {
        return NULL;
    }

    resource_span = ctr_resource_span_create(ctr);
    scope_span = ctr_scope_span_create(resource_span);

    attr = ctr_attributes_create();
    ctr_attributes_set_string(attr, "scope.key", "value");
    scope = ctr_instrumentation_scope_create("scope", "1.0", 0, attr);
    ctr_scope_span_set_instrumentation_scope(scope_span, scope);

    span = ctr_span_create(ctr, scope_span, "span", NULL);
    ctr_span_set_trace_id(span, trace_id, sizeof(trace_id));
    ctr_span_set_span_id(span, span_id, sizeof(span_id));

    return ctr;
}

/*
 * When the instrumentation scope of a reconciled trace cannot be created,
 * the attributes copied for it must be released.
 */
static void tail_scope_failure_check(const char *legacy_reconcile)
{
    int ret;
    size_t out_size = 0;
    void *out_buf = NULL;
    struct ctrace *ctr;
    struct flb_config *config;
    struct flb_processor *proc;
    struct flb_processor_unit *unit;
    struct mk_list *head;
    struct flb_sched *sched;
    struct flb_sched_timer *timer;
    struct cfl_kvlist *map;
    struct cfl_variant *settings;

    flb_init_env();
    config = flb_config_init();
    TEST_ASSERT(config != NULL);
    config->evl = mk_event_loop_create(64);
    TEST_ASSERT(config->evl != NULL);
    config->sched = flb_sched_create(config, config->evl);
    TEST_ASSERT(config->sched != NULL);
    flb_sched_ctx_set(config->sched);

    proc = flb_processor_create(config, "sampling", NULL, 0);
    TEST_ASSERT(proc != NULL);
    unit = flb_processor_unit_create(proc, FLB_PROCESSOR_TRACES, "sampling");
    TEST_ASSERT(unit != NULL);
    TEST_ASSERT(flb_processor_unit_set_property_str(unit, "type", "tail") == 0);

    map = cfl_kvlist_create();
    TEST_ASSERT(map != NULL);
    TEST_ASSERT(cfl_kvlist_insert_string(map, "decision_wait", "1s") == 0);
    TEST_ASSERT(cfl_kvlist_insert_string(map, "legacy_reconcile",
                                         (char *) legacy_reconcile) == 0);
    settings = cfl_variant_create_from_kvlist(map);
    TEST_ASSERT(settings != NULL);
    TEST_ASSERT(flb_processor_unit_set_property(unit, "sampling_settings",
                                                settings) == 0);
    TEST_ASSERT(flb_processor_init(proc) == FLB_PROCESSOR_SUCCESS);

    ctr = sampling_test_trace_create();
    TEST_ASSERT(ctr != NULL);
    ret = flb_processor_run(proc, 0, FLB_PROCESSOR_TRACES, "test", 4,
                            ctr, 0, &out_buf, &out_size);
    TEST_CHECK(ret == 0);
    if (out_buf != NULL && out_buf != ctr) {
        ctr_destroy(out_buf);
    }

    /* Let the decision wait pass, then run the flush timer by hand */
    sleep(2);

    wrap_scope_create_failures = 0;
    wrap_failed_attr = NULL;
    wrap_failed_attr_destroyed = FLB_FALSE;
    wrap_dispatched = 0;
    wrap_fail_scope_create = FLB_TRUE;

    sched = config->sched;
    mk_list_foreach(head, &sched->timers) {
        timer = mk_list_entry(head, struct flb_sched_timer, _head);
        if (timer->cb != NULL && timer->data != NULL) {
            timer->cb(config, timer->data);
        }
    }

    wrap_fail_scope_create = FLB_FALSE;

    TEST_CHECK(wrap_dispatched == 1);
    if (TEST_CHECK(wrap_scope_create_failures == 1)) {
        if (!TEST_CHECK(wrap_failed_attr_destroyed == FLB_TRUE)) {
            TEST_MSG("the copied scope attributes were not released");
        }
    }

    flb_processor_destroy(proc);
    cfl_variant_destroy(settings);
    flb_sched_ctx_set(NULL);
    flb_config_exit(config);
}

static void processor_sampling_tail_scope_failure(void)
{
    tail_scope_failure_check("false");
}

static void processor_sampling_tail_scope_failure_legacy(void)
{
    tail_scope_failure_check("true");
}
#endif

TEST_LIST = {
    {"processor_sampling_init", processor_sampling_init},
#ifdef FLB_TEST_SAMPLING_WRAP
    {"processor_sampling_tail_scope_failure",
     processor_sampling_tail_scope_failure},
    {"processor_sampling_tail_scope_failure_legacy",
     processor_sampling_tail_scope_failure_legacy},
#endif
    {NULL, NULL}
};
