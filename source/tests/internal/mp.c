/* -*- Mode: C; tab-width: 4; indent-tabs-mode: nil; c-basic-offset: 4 -*- */

#include <fluent-bit/flb_compat.h>
#include <fluent-bit/flb_info.h>
#include <fluent-bit/flb_mem.h>
#include <fluent-bit/flb_pack.h>
#include <fluent-bit/flb_mp.h>
#include <fluent-bit/flb_mp_preflight.h>
#include <msgpack.h>
#include <ctraces/ctraces.h>

#include "flb_tests_internal.h"


#include <sys/types.h>
#include <sys/stat.h>

#define APACHE_10K    FLB_TESTS_DATA_PATH "/data/mp/apache_10k.mp"

void test_count()
{
    int ret;
    int count;
    char *data;
    size_t len;
    struct stat st;

    ret = stat(APACHE_10K, &st);
    if (ret == -1) {
        exit(1);
    }
    len = st.st_size;

    data = mk_file_to_buffer(APACHE_10K);
    TEST_CHECK(data != NULL);

    count = flb_mp_count(data, len);
    TEST_CHECK(count == 10000);
    flb_free(data);
}

void test_map_header()
{
    int i;
    int ret;
    size_t off = 0;
    msgpack_packer mp_pck;
    msgpack_object root;
    msgpack_sbuffer mp_sbuf;
    msgpack_unpacked result;
    struct flb_mp_map_header mh;

    msgpack_sbuffer_init(&mp_sbuf);
    msgpack_packer_init(&mp_pck, &mp_sbuf, msgpack_sbuffer_write);

    /* Init map header */
    flb_mp_map_header_init(&mh, &mp_pck);

    /* Append 1000 items */
    for (i = 0; i < 100; i++) {
        flb_mp_map_header_append(&mh);
        msgpack_pack_str(&mp_pck, 3);
        msgpack_pack_str_body(&mp_pck, "key", 3);
        msgpack_pack_uint64(&mp_pck, i);
    }
    flb_mp_map_header_end(&mh);

    /* Unpack and check */
    msgpack_unpacked_init(&result);
    ret = msgpack_unpack_next(&result, mp_sbuf.data, mp_sbuf.size, &off);
    TEST_CHECK(ret == MSGPACK_UNPACK_SUCCESS);

    root = result.data;
    TEST_CHECK(root.type == MSGPACK_OBJECT_MAP);
    TEST_CHECK(root.via.array.size == 100);

    msgpack_unpacked_destroy(&result);
    msgpack_sbuffer_destroy(&mp_sbuf);
}

void test_accessor_keys_remove()
{
    int len;
    int ret;
    int type;
    size_t off = 0;
    char *buf;
    size_t size;
    char *out_buf;
    size_t out_size;
    char *json;
    msgpack_unpacked result;
    msgpack_object map;
    struct flb_mp_accessor *mpa;
    struct mk_list patterns;

    /* Sample JSON message */
    json =
        "{\"key1\": \"something\", "
        "\"kubernetes\": "
        "   [true, "
        "    false, "
        "    {\"a\": false, "
        "     \"annotations\": { "
        "                       \"fluentbit.io/tag\": \"thetag\","
        "                       \"extra\": false"
        "}}]}";

    /* Convert to msgpack */
    len = strlen(json);
    ret = flb_pack_json(json, len, &buf, &size, &type, NULL);
    TEST_CHECK(ret == 0);
    if (ret == -1) {
        exit(EXIT_FAILURE);
    }

    /* Unpack the content */
    msgpack_unpacked_init(&result);
    msgpack_unpack_next(&result, buf, size, &off);
    map = result.data;

    /* Create list of patterns */
    flb_slist_create(&patterns);
    flb_slist_add(&patterns, "$kubernetes[2]['annotations']['fluentbit.io/tag']");
    flb_slist_add(&patterns, "$key1");

    /* Create mp accessor */
    mpa = flb_mp_accessor_create(&patterns);
    TEST_CHECK(mpa != NULL);

    /* Remove the entry that matches the pattern(s) */
    ret = flb_mp_accessor_keys_remove(mpa, &map, (void *) &out_buf, &out_size);
    TEST_CHECK(ret == FLB_TRUE);

    printf("\n=== ORIGINAL  ===\n");
    flb_pack_print(buf, size);
    flb_free(buf);

    printf("=== FINAL MAP ===\n");
    if (ret == FLB_TRUE) {
        flb_pack_print(out_buf, out_size);
        flb_free(out_buf);
    }

    flb_mp_accessor_destroy(mpa);
    flb_slist_destroy(&patterns);
    msgpack_unpacked_destroy(&result);
}

/* https://github.com/fluent/fluent-bit/issues/5546 */
void test_keys_remove_subkey_key()
{
    int len;
    int ret;
    int type;
    size_t off = 0;
    char *buf;
    size_t size;
    char *out_buf;
    size_t out_size;
    char *json;
    char final_json[2048] = {0};
    msgpack_unpacked result;
    msgpack_unpacked result_final;
    msgpack_object map;
    struct flb_mp_accessor *mpa;
    struct mk_list patterns;

    /* Sample JSON message */
    json =
        "{\"key1\": \"something\", "
        "\"kubernetes\": "
        "   [true, "
        "    false, "
        "    {\"a\": false, "
        "     \"annotations\": { "
        "                       \"fluentbit.io/tag\": \"thetag\","
        "                       \"extra\": false"
        "}}]}";

    /* Convert to msgpack */
    len = strlen(json);
    ret = flb_pack_json(json, len, &buf, &size, &type, NULL);
    TEST_CHECK(ret == 0);
    if (ret == -1) {
        exit(EXIT_FAILURE);
    }

    /* Unpack the content */
    msgpack_unpacked_init(&result);
    msgpack_unpack_next(&result, buf, size, &off);
    map = result.data;

    /* Create list of patterns */
    flb_slist_create(&patterns);

    /* sub key -> key */
    flb_slist_add(&patterns, "$kubernetes[2]['annotations']['fluentbit.io/tag']");
    flb_slist_add(&patterns, "$kubernetes");


    /* Create mp accessor */
    mpa = flb_mp_accessor_create(&patterns);
    TEST_CHECK(mpa != NULL);

    /* Remove the entry that matches the pattern(s) */
    ret = flb_mp_accessor_keys_remove(mpa, &map, (void *) &out_buf, &out_size);
    TEST_CHECK(ret == FLB_TRUE);

    printf("\n=== ORIGINAL  ===\n");
    flb_pack_print(buf, size);
    flb_free(buf);

    printf("=== FINAL MAP ===\n");
    if (ret == FLB_TRUE) {
        flb_pack_print(out_buf, out_size);
    }
    msgpack_unpacked_destroy(&result);

    off = 0;
    msgpack_unpacked_init(&result_final);
    msgpack_unpack_next(&result_final, out_buf, out_size, &off);
    flb_msgpack_to_json(&final_json[0], sizeof(final_json), &result_final.data, FLB_TRUE);

    if (!TEST_CHECK(strstr(&final_json[0] ,"kubernetes") == NULL)) {
        TEST_MSG("kubernetes field should be removed");
    }

    msgpack_unpacked_destroy(&result_final);

    flb_free(out_buf);
    flb_mp_accessor_destroy(mpa);
    flb_slist_destroy(&patterns);

}

void test_remove_sibling_subkeys()
{
    int len;
    int ret;
    int type;
    size_t off = 0;
    char *buf;
    size_t size;
    char *out_buf;
    size_t out_size;
    char *json;
    char final_json[2048] = {0};
    msgpack_unpacked result;
    msgpack_unpacked result_final;
    msgpack_object map;
    struct flb_mp_accessor *mpa;
    struct mk_list patterns;

    /* Sample JSON message */
    json =
        "{"
        "\"kubernetes\": {"
            "\"pod_id\": \"id\","
            "\"pod_name\": \"name\","
            "\"host\": \"localhost\","
            "\"labels\": {"
                "\"app\": \"myapp\","
                "\"tier\": \"backend\""
            "}"
        "},"
        "\"msg\": \"kernel panic\""
        "}";

    /* Convert to msgpack */
    len = strlen(json);
    ret = flb_pack_json(json, len, &buf, &size, &type, NULL);
    TEST_CHECK(ret == 0);
    if (ret == -1) {
        exit(EXIT_FAILURE);
    }

    /* Unpack the content */
    msgpack_unpacked_init(&result);
    msgpack_unpack_next(&result, buf, size, &off);
    map = result.data;

    /* Create list of patterns */
    flb_slist_create(&patterns);

    /* sub key -> key */
    flb_slist_add(&patterns, "$kubernetes['pod_name']");
    flb_slist_add(&patterns, "$kubernetes['foo']");
    flb_slist_add(&patterns, "$kubernetes['pod_id']");
    flb_slist_add(&patterns, "$kubernetes['labels']['tier']");
    flb_slist_add(&patterns, "$time");


    /* Create mp accessor */
    mpa = flb_mp_accessor_create(&patterns);
    TEST_CHECK(mpa != NULL);

    /* Remove the entry that matches the pattern(s) */
    ret = flb_mp_accessor_keys_remove(mpa, &map, (void *) &out_buf, &out_size);
    TEST_CHECK(ret == FLB_TRUE);

    printf("\n=== ORIGINAL  ===\n");
    flb_pack_print(buf, size);
    flb_free(buf);

    printf("=== FINAL MAP ===\n");
    if (ret == FLB_TRUE) {
        flb_pack_print(out_buf, out_size);
    }
    msgpack_unpacked_destroy(&result);

    off = 0;
    msgpack_unpacked_init(&result_final);
    msgpack_unpack_next(&result_final, out_buf, out_size, &off);
    flb_msgpack_to_json(&final_json[0], sizeof(final_json), &result_final.data, FLB_TRUE);

    if (!TEST_CHECK(strstr(&final_json[0] ,"pod_id") == NULL)) {
        TEST_MSG("pod_id field should be removed");
    }
    if (!TEST_CHECK(strstr(&final_json[0] ,"pod_name") == NULL)) {
        TEST_MSG("pod_name field should be removed");
    }
    if (!TEST_CHECK(strstr(&final_json[0] ,"tier") == NULL)) {
        TEST_MSG("tier field should be removed");
    }
    if (!TEST_CHECK(strstr(&final_json[0] ,"app") != NULL)) {
        TEST_MSG("app field should not be removed");
    }

    msgpack_unpacked_destroy(&result_final);

    flb_free(out_buf);
    flb_mp_accessor_destroy(mpa);
    flb_slist_destroy(&patterns);

}

void remove_subkey_keys(char *list[], int list_size, int index_start)
{
    int len;
    int ret;
    int type;
    size_t off = 0;
    char *buf;
    size_t size;
    char *out_buf;
    size_t out_size;
    char *json;
    char final_json[2048] = {0};
    msgpack_unpacked result;
    msgpack_unpacked result_final;
    msgpack_object map;
    struct flb_mp_accessor *mpa;
    struct mk_list patterns;
    int i;
    int count = 0;

    /* Sample JSON message */
    json =
        "{\"key1\": \"something\", "
        "\"kubernetes\": "
        "   [true, "
        "    false, "
        "    {\"a\": false, "
        "     \"annotations\": { "
        "                       \"fluentbit.io/tag\": \"thetag\","
        "                       \"extra\": false"
        "}}]}";

    /* Convert to msgpack */
    len = strlen(json);
    ret = flb_pack_json(json, len, &buf, &size, &type, NULL);
    TEST_CHECK(ret == 0);
    if (ret == -1) {
        exit(EXIT_FAILURE);
    }

    /* Unpack the content */
    msgpack_unpacked_init(&result);
    msgpack_unpack_next(&result, buf, size, &off);
    map = result.data;

    /* Create list of patterns */
    flb_slist_create(&patterns);

    /* sub keys */
    for (i=index_start; count<list_size; i++) {
        if (i>=list_size) {
            i = 0;
        }
        flb_slist_add(&patterns, list[i]);
        count++;
    }

    /* Create mp accessor */
    mpa = flb_mp_accessor_create(&patterns);
    TEST_CHECK(mpa != NULL);

    /* Remove the entry that matches the pattern(s) */
    ret = flb_mp_accessor_keys_remove(mpa, &map, (void *) &out_buf, &out_size);
    TEST_CHECK(ret == FLB_TRUE);

    printf("\n=== ORIGINAL  ===\n");
    flb_pack_print(buf, size);
    flb_free(buf);

    printf("=== FINAL MAP ===\n");
    if (ret == FLB_TRUE) {
        flb_pack_print(out_buf, out_size);
    }
    msgpack_unpacked_destroy(&result);

    off = 0;
    msgpack_unpacked_init(&result_final);
    msgpack_unpack_next(&result_final, out_buf, out_size, &off);
    flb_msgpack_to_json(&final_json[0], sizeof(final_json), &result_final.data, FLB_TRUE);

    if (!TEST_CHECK(strstr(&final_json[0] ,"kubernetes") == NULL)) {
        TEST_MSG("kubernetes field should be removed");
    }

    msgpack_unpacked_destroy(&result_final);

    flb_free(out_buf);
    flb_mp_accessor_destroy(mpa);
    flb_slist_destroy(&patterns);
}

void test_keys_remove_subkey_keys()
{
    char *list[] = {"$kubernetes[2]['annotations']['fluentbit.io/tag']",
                    "$kubernetes[2]['a']",
                    "$kubernetes"};
    char *list2[] = {"$kubernetes[2]['annotations']['fluentbit.io/tag']",
                     "$kubernetes",
                     "$kubernetes[2]['a']"};

    int size = sizeof(list)/sizeof(char*);
    int i;

    for (i=0; i<size; i++) {
        remove_subkey_keys(list, size, i);
    }
    for (i=0; i<size; i++) {
        remove_subkey_keys(list2, size, i);
    }
}

void test_object_to_cfl_to_msgpack()
{
    int len;
    int ret;
    int type;
    size_t off = 0;
    char *buf;
    size_t size;
    char *out_buf;
    size_t out_size;
    char *json;
    char final_json[2048] = {0};
    msgpack_unpacked result;
    msgpack_unpacked result_final;
    msgpack_object map;
    struct flb_mp_accessor *mpa;
    struct cfl_object *obj;
    struct mk_list patterns;
    flb_sds_t buf1;
    flb_sds_t buf2;

    /* Sample JSON message */
    json =
        "{\"key1\": \"something\", "
        "\"kubernetes\": "
        "   [true, "
        "    false, "
        "    null, "
        "    -10,"
        "    123456,"
        "    789.123,"
        "    {\"a\": false, "
        "     \"annotations\": { "
        "                       \"fluentbit.io/tag\": \"thetag\","
        "                       \"extra\": false"
        "}}]}";

    /* Convert to msgpack */
    len = strlen(json);
    ret = flb_pack_json(json, len, &buf, &size, &type, NULL);
    TEST_CHECK(ret == 0);
    if (ret == -1) {
        exit(EXIT_FAILURE);
    }

    printf("\n");
    printf("\n>> original JSON in msgpack:\n");
    flb_pack_print(buf, size);

    /* Unpack msgpack to get a msgpack object, and convert it to CFL */
    /* Unpack the content */
    msgpack_unpacked_init(&result);
    msgpack_unpack_next(&result, buf, size, &off);
    map = result.data;

    obj = flb_mp_object_to_cfl(&map);
    TEST_CHECK(obj != NULL);

    /* Print the CFL object*/
    printf("\n>> CFL print:\n");
    cfl_object_print(stdout, obj);

    /* Convert back the CFL Object to a msgpack buffer. */
    ret = flb_mp_cfl_to_msgpack(obj, &out_buf, &out_size);
    TEST_CHECK(ret == 0);

    /* Print msgpack */

    printf("\n>> CFL to msgpack content:\n");
    flb_pack_print(out_buf, out_size);

    /*
     * Convert buf (msgpack 1 buffer) to JSON, and compare the strings
     * generated by out_buf (msgpack 2 buffer). They must match.
     */
    buf1 = flb_msgpack_raw_to_json_sds(buf, size, FLB_TRUE);
    buf2 = flb_msgpack_raw_to_json_sds(out_buf, out_size, FLB_TRUE);

    ret = strcmp(buf1, buf2);
    printf("\n>> Compare JSON buf1 v/s JSON buf2 (ret=%i):\n", ret);
    TEST_CHECK(ret == 0);
    printf("[buf1]: %s\n", buf1);
    printf("[buf2]: %s\n\n", buf2);

    flb_sds_destroy(buf1);
    flb_sds_destroy(buf2);

    msgpack_unpacked_destroy(&result);
    flb_free(buf);
    flb_free(out_buf);

    cfl_object_destroy(obj);
}

void test_validate_trace_chunk()
{
    int codes[] = {0, 1, 2, -2147483647 - 1, -1, 3, 2147483647};
    int ret;
    int count;
    size_t index;
    size_t size;
    size_t processed;
    char *packed;
    char invalid = '\xc1';
    msgpack_sbuffer buffer;
    struct ctrace *trace;
    struct ctrace_resource_span *resource;
    struct ctrace_scope_span *scope;
    struct ctrace_span *span;

    msgpack_sbuffer_init(&buffer);
    for (index = 0; index < sizeof(codes) / sizeof(codes[0]); index++) {
        trace = ctr_create(NULL);
        TEST_ASSERT(trace != NULL);
        resource = ctr_resource_span_create(trace);
        TEST_ASSERT(resource != NULL);
        scope = ctr_scope_span_create(resource);
        TEST_ASSERT(scope != NULL);
        span = ctr_span_create(trace, scope, "trace", NULL);
        TEST_ASSERT(span != NULL);
        TEST_ASSERT(ctr_span_set_status(span, codes[index], "message") == 0);
        TEST_ASSERT(ctr_encode_msgpack_create(trace, &packed, &size) == 0);
        TEST_ASSERT(msgpack_sbuffer_write(&buffer, packed, size) == 0);
        ctr_encode_msgpack_destroy(packed);
        ctr_destroy(trace);
    }

    ret = flb_mp_validate_trace_chunk(buffer.data, buffer.size, &count, &processed);
    TEST_CHECK(ret == 0);
    TEST_CHECK(count == 7);
    TEST_CHECK(processed == buffer.size);

    ret = flb_mp_validate_trace_chunk(buffer.data, buffer.size - 1, &count, &processed);
    TEST_CHECK(ret == -1);
    TEST_CHECK(count == 6);
    TEST_CHECK(processed < buffer.size - 1);

    TEST_ASSERT(msgpack_sbuffer_write(&buffer, &invalid, 1) == 0);
    ret = flb_mp_validate_trace_chunk(buffer.data, buffer.size, &count, &processed);
    TEST_CHECK(ret == -1);
    TEST_CHECK(count == 7);
    TEST_CHECK(processed == buffer.size - 1);

    ret = flb_mp_validate_trace_chunk(&invalid, 1, &count, &processed);
    TEST_CHECK(ret == -1);
    TEST_CHECK(count == 0);
    TEST_CHECK(processed == 0);

    ret = flb_mp_validate_trace_chunk(NULL, 0, &count, &processed);
    TEST_CHECK(ret == 0);
    TEST_CHECK(count == 0);
    TEST_CHECK(processed == 0);
    msgpack_sbuffer_destroy(&buffer);
}

/* Budget checks must run before msgpack-c sees attacker-controlled counts. */
static void test_preflight(void)
{
    struct flb_mp_preflight *scan;
    size_t consumed;
    size_t cost;
    size_t required;
    size_t i;
    int ret;
    char deep[MSGPACK_EMBED_STACK_SIZE + 1];
    char large_string[16387];
    const char array[] = "\xdd\xff\xff\xff\xff";
    const char map[] = "\xdf\xff\xff\xff\xff";
    const char valid[] = "\x92\x01\x81\xa1k\x02";
    const char nested[] = "\x92\xdd\x00\x00\x00\x64";
    const char invalid[] = "\xc1";
    const char sequence[] = "\x91\x01\x91\x02";
    const char long_string[] = "\xdb\xff\xff\xff\xff";

    scan = flb_mp_preflight_create(6144000, 6144000);
    TEST_ASSERT(scan != NULL);
    ret = flb_mp_preflight_scan(scan, array, 5, &consumed, &cost);
    TEST_CHECK(ret == -1);
    flb_mp_preflight_reset(scan, 6144000, 6144000);
    TEST_CHECK(flb_mp_preflight_scan(scan, map, 5, &consumed, &cost) == -1);

    flb_mp_preflight_reset(scan, 6144000, 6144000);
    TEST_CHECK(flb_mp_preflight_scan(scan, array, 2, &consumed, &cost) == 0);
    TEST_CHECK(flb_mp_preflight_scan(scan, array, 5, &consumed, &cost) == -1);

    flb_mp_preflight_reset(scan, 6144000, 6144000);
    for (i = 1; i < sizeof(valid); i++) {
        ret = flb_mp_preflight_scan(scan, valid, i, &consumed, &cost);
        TEST_CHECK(ret == (i == sizeof(valid) - 1 ? 1 : 0));
    }
    required = cost;
    TEST_CHECK(consumed == sizeof(valid) - 1);
    TEST_CHECK(required >= MSGPACK_ZONE_CHUNK_SIZE);
    flb_mp_preflight_reset(scan, required, 6144000);
    TEST_CHECK(flb_mp_preflight_scan(scan, valid, sizeof(valid) - 1, &consumed, &cost) == 1);
    flb_mp_preflight_reset(scan, required - 1, 6144000);
    TEST_CHECK(flb_mp_preflight_scan(scan, valid, sizeof(valid) - 1, &consumed, &cost) == -1);

    flb_mp_preflight_reset(scan, 128, 6144000);
    TEST_CHECK(flb_mp_preflight_scan(scan, nested, sizeof(nested) - 1, &consumed, &cost) == -1);
    flb_mp_preflight_reset(scan, 6144000, 6144000);
    memset(deep, 0x91, sizeof(deep));
    TEST_CHECK(flb_mp_preflight_scan(scan, deep, sizeof(deep), &consumed, &cost) == -1);
    flb_mp_preflight_reset(scan, 6144000, 6144000);
    TEST_CHECK(flb_mp_preflight_scan(scan, invalid, 1, &consumed, &cost) == -1);
    TEST_CHECK(flb_mp_preflight_sequence(valid, sizeof(valid) - 1, required) == 0);
    TEST_CHECK(flb_mp_preflight_sequence(valid, sizeof(valid) - 2, required) == -1);
    TEST_CHECK(flb_mp_preflight_sequence(array, 5, 6144000) == -1);
    TEST_CHECK(flb_mp_preflight_sequence(sequence, sizeof(sequence) - 1, required) == -1);
    TEST_CHECK(flb_mp_preflight_sequence(sequence, sizeof(sequence) - 1, 2 * required) == 0);
    TEST_CHECK(flb_mp_preflight_sequence_limited(sequence, sizeof(sequence) - 1,
                                                  2 * required, 3) == -1);
    TEST_CHECK(flb_mp_preflight_sequence_limited(sequence, sizeof(sequence) - 1,
                                                  2 * required, 4) == 0);
    flb_mp_preflight_reset(scan, 6144000, 6144000);
    TEST_CHECK(flb_mp_preflight_scan(scan, long_string, 5, &consumed, &cost) == -1);
    memset(large_string, 'a', sizeof(large_string));
    large_string[0] = (char) 0xda;
    large_string[1] = 0x40;
    large_string[2] = 0;
    flb_mp_preflight_reset(scan, required, sizeof(large_string));
    TEST_CHECK(flb_mp_preflight_scan(scan, large_string, sizeof(large_string),
                                     &consumed, &cost) == 1);
    flb_mp_preflight_reset(scan, required, sizeof(large_string) - 1);
    TEST_CHECK(flb_mp_preflight_scan(scan, large_string, sizeof(large_string),
                                     &consumed, &cost) == -1);
    flb_mp_preflight_destroy(scan);
}

static void test_preflight_formats(void)
{
    struct flb_mp_preflight *scan;
    msgpack_sbuffer buffer;
    msgpack_packer packer;
    msgpack_unpacked result;
    size_t consumed;
    size_t cost;
    size_t offset;
    size_t i;
    size_t limit;
    int ret;
    char bytes[300];

    memset(bytes, 'a', sizeof(bytes));
    scan = flb_mp_preflight_create(6144000, 6144000);
    TEST_ASSERT(scan != NULL);
    msgpack_sbuffer_init(&buffer);
    msgpack_packer_init(&packer, &buffer, msgpack_sbuffer_write);
    msgpack_pack_array(&packer, 20);
    msgpack_pack_nil(&packer);
    msgpack_pack_true(&packer);
    msgpack_pack_false(&packer);
    msgpack_pack_uint8(&packer, 200);
    msgpack_pack_uint16(&packer, 1000);
    msgpack_pack_uint32(&packer, 100000);
    msgpack_pack_uint64(&packer, UINT64_MAX);
    msgpack_pack_int8(&packer, -100);
    msgpack_pack_int16(&packer, -1000);
    msgpack_pack_int32(&packer, -100000);
    msgpack_pack_int64(&packer, INT64_MIN);
    msgpack_pack_float(&packer, 1.5);
    msgpack_pack_double(&packer, 2.5);
    msgpack_pack_str(&packer, sizeof(bytes));
    msgpack_pack_str_body(&packer, bytes, sizeof(bytes));
    msgpack_pack_bin(&packer, sizeof(bytes));
    msgpack_pack_bin_body(&packer, bytes, sizeof(bytes));
    msgpack_pack_ext(&packer, sizeof(bytes), 1);
    msgpack_pack_ext_body(&packer, bytes, sizeof(bytes));
    msgpack_pack_ext(&packer, 0, 1);
    msgpack_pack_ext(&packer, 8, 0);
    msgpack_pack_ext_body(&packer, bytes, 8);
    msgpack_pack_map(&packer, 0);
    msgpack_pack_array(&packer, 2000);
    for (i = 0; i < 2000; i++) {
        msgpack_pack_map(&packer, 1);
        msgpack_pack_str(&packer, 1);
        msgpack_pack_str_body(&packer, "k", 1);
        msgpack_pack_nil(&packer);
    }
    for (i = 1; i <= buffer.size; i++) {
        ret = flb_mp_preflight_scan(scan, buffer.data, i, &consumed, &cost);
        TEST_CHECK(ret == (i == buffer.size ? 1 : 0));
    }
    TEST_CHECK(consumed == buffer.size);
    limit = cost;
    TEST_CHECK(limit > MSGPACK_ZONE_CHUNK_SIZE);
    flb_mp_preflight_reset(scan, limit, 6144000);
    TEST_CHECK(flb_mp_preflight_scan(scan, buffer.data, buffer.size, &consumed, &cost) == 1);
    flb_mp_preflight_reset(scan, limit - 1, 6144000);
    TEST_CHECK(flb_mp_preflight_scan(scan, buffer.data, buffer.size, &consumed, &cost) == -1);
    msgpack_unpacked_init(&result);
    offset = 0;
    TEST_CHECK(msgpack_unpack_next(&result, buffer.data, buffer.size, &offset) ==
               MSGPACK_UNPACK_SUCCESS);
    TEST_CHECK(offset == buffer.size);
    msgpack_unpacked_destroy(&result);
    msgpack_sbuffer_destroy(&buffer);
    flb_mp_preflight_destroy(scan);
}

#ifdef FLB_TEST_MP_WRAP_CFL
/*
 * The test binary is linked with --wrap for these CFL functions, so a test
 * can make one of them fail and check what flb_mp_object_to_cfl() releases.
 */
struct cfl_variant *__real_cfl_variant_create_from_kvlist(struct cfl_kvlist *value);
int __real_cfl_container_adopt_variant(struct cfl_variant *variant);
void __real_cfl_kvlist_destroy(struct cfl_kvlist *list);

static int wrap_fail_variant_create = FLB_FALSE;
static int wrap_fail_adopt = FLB_FALSE;
static struct cfl_kvlist *wrap_failed_kvlist = NULL;
static int wrap_failed_kvlist_destroyed = FLB_FALSE;

struct cfl_variant *__wrap_cfl_variant_create_from_kvlist(struct cfl_kvlist *value)
{
    if (wrap_fail_variant_create) {
        wrap_fail_variant_create = FLB_FALSE;
        wrap_failed_kvlist = value;
        return NULL;
    }

    return __real_cfl_variant_create_from_kvlist(value);
}

int __wrap_cfl_container_adopt_variant(struct cfl_variant *variant)
{
    if (wrap_fail_adopt) {
        wrap_fail_adopt = FLB_FALSE;
        if (variant != NULL && variant->type == CFL_VARIANT_KVLIST) {
            wrap_failed_kvlist = variant->data.as_kvlist;
        }
        return -1;
    }

    return __real_cfl_container_adopt_variant(variant);
}

void __wrap_cfl_kvlist_destroy(struct cfl_kvlist *list)
{
    if (list != NULL && list == wrap_failed_kvlist) {
        wrap_failed_kvlist_destroyed = FLB_TRUE;
        wrap_failed_kvlist = NULL;
    }

    __real_cfl_kvlist_destroy(list);
}

static void object_to_cfl_failure(int *fail_flag)
{
    int ret;
    int type;
    char *buf;
    size_t size;
    size_t off = 0;
    char *json = "{\"key\": \"value\", \"nested\": {\"a\": 1}}";
    msgpack_unpacked result;
    struct cfl_object *obj;

    ret = flb_pack_json(json, strlen(json), &buf, &size, &type, NULL);
    if (!TEST_CHECK(ret == 0)) {
        return;
    }

    msgpack_unpacked_init(&result);
    ret = msgpack_unpack_next(&result, buf, size, &off);
    TEST_CHECK(ret == MSGPACK_UNPACK_SUCCESS);

    wrap_failed_kvlist = NULL;
    wrap_failed_kvlist_destroyed = FLB_FALSE;
    *fail_flag = FLB_TRUE;

    obj = flb_mp_object_to_cfl(&result.data);
    *fail_flag = FLB_FALSE;

    TEST_CHECK(obj == NULL);
    if (obj) {
        cfl_object_destroy(obj);
    }

    /* The converted kvlist must be released exactly once, not leaked */
    if (!TEST_CHECK(wrap_failed_kvlist_destroyed == FLB_TRUE)) {
        TEST_MSG("the converted kvlist was not released");
    }

    msgpack_unpacked_destroy(&result);
    flb_free(buf);
}

/* A failure to wrap the converted map in a variant must not leak it */
void test_object_to_cfl_variant_failure()
{
    object_to_cfl_failure(&wrap_fail_variant_create);
}

/* A failure to adopt the variant must release it, and only once */
void test_object_to_cfl_adopt_failure()
{
    object_to_cfl_failure(&wrap_fail_adopt);
}
#endif

/* A converted map keeps the kvlist object type */
void test_object_to_cfl_type()
{
    int ret;
    int type;
    char *buf;
    size_t size;
    size_t off = 0;
    char *json = "{\"key\": \"value\"}";
    msgpack_unpacked result;
    struct cfl_object *obj;

    ret = flb_pack_json(json, strlen(json), &buf, &size, &type, NULL);
    if (!TEST_CHECK(ret == 0)) {
        return;
    }

    msgpack_unpacked_init(&result);
    ret = msgpack_unpack_next(&result, buf, size, &off);
    TEST_CHECK(ret == MSGPACK_UNPACK_SUCCESS);

    obj = flb_mp_object_to_cfl(&result.data);
    if (TEST_CHECK(obj != NULL)) {
        TEST_CHECK(obj->type == CFL_OBJECT_KVLIST);
        TEST_CHECK(obj->variant != NULL &&
                   obj->variant->type == CFL_VARIANT_KVLIST);
        cfl_object_destroy(obj);
    }

    msgpack_unpacked_destroy(&result);
    flb_free(buf);
}

TEST_LIST = {
    {"preflight", test_preflight},
    {"preflight_formats", test_preflight_formats},
    {"validate_trace_chunk" , test_validate_trace_chunk},
    {"count"                , test_count},
    {"map_header"           , test_map_header},
    {"accessor_keys_remove" , test_accessor_keys_remove},
    {"accessor_keys_remove_subkey_key" , test_keys_remove_subkey_key},
    {"accessor_keys_remove_subkey_keys" , test_keys_remove_subkey_keys},
    {"object_to_cfl_to_msgpack" , test_object_to_cfl_to_msgpack},
    {"test_remove_sibling_subkeys" , test_remove_sibling_subkeys},
    {"object_to_cfl_type" , test_object_to_cfl_type},
#ifdef FLB_TEST_MP_WRAP_CFL
    {"object_to_cfl_variant_failure" , test_object_to_cfl_variant_failure},
    {"object_to_cfl_adopt_failure" , test_object_to_cfl_adopt_failure},
#endif
    { 0 }
};
