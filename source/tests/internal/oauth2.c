/* -*- Mode: C; tab-width: 4; indent-tabs-mode: nil; c-basic-offset: 4 -*- */

#include <fluent-bit/flb_info.h>
#include <fluent-bit/flb_sds.h>
#include <fluent-bit/flb_oauth2.h>

#include <string.h>

#include "flb_tests_internal.h"

static void populate_parse_ctx(struct flb_oauth2 *ctx,
                               const char *access_token,
                               const char *token_type,
                               uint64_t expires_in)
{
    ctx->access_token = flb_sds_create(access_token);
    ctx->token_type = flb_sds_create(token_type);
    ctx->expires_in = expires_in;
}

static void destroy_parse_ctx(struct flb_oauth2 *ctx)
{
    flb_sds_destroy(ctx->access_token);
    flb_sds_destroy(ctx->token_type);
}

void test_parse_accepts_valid_response(void)
{
    int ret;
    struct flb_oauth2 ctx = {0};
    const char *payload = "{\"access_token\":\"new-token\","
                          "\"token_type\":\"Bearer\","
                          "\"expires_in\":3600}";

    populate_parse_ctx(&ctx, "old-token", "OldBearer", 1200);

    ret = flb_oauth2_parse_json_response(payload, strlen(payload), &ctx);

    TEST_CHECK(ret == 0);
    TEST_CHECK(strcmp(ctx.access_token, "new-token") == 0);
    TEST_CHECK(strcmp(ctx.token_type, "Bearer") == 0);
    TEST_CHECK(ctx.expires_in == 3240);

    destroy_parse_ctx(&ctx);
}

void test_parse_accepts_max_expires_in(void)
{
    int ret;
    struct flb_oauth2 ctx = {0};
    /* exactly FLB_OAUTH2_MAX_EXPIRES_IN must still be accepted */
    const char *payload = "{\"access_token\":\"t\","
                          "\"token_type\":\"Bearer\","
                          "\"expires_in\":315360000}";

    ret = flb_oauth2_parse_json_response(payload, strlen(payload), &ctx);

    TEST_CHECK(ret == 0);
    TEST_CHECK(ctx.expires_in ==
               FLB_OAUTH2_MAX_EXPIRES_IN - (FLB_OAUTH2_MAX_EXPIRES_IN / 10));

    destroy_parse_ctx(&ctx);
}

void test_parse_rejects_invalid_expires_in(void)
{
    int index;
    int ret;
    struct flb_oauth2 ctx;
    const char *payloads[] = {
        "{\"access_token\":\"t\",\"token_type\":\"Bearer\",\"expires_in\":\"\"}",
        "{\"access_token\":\"t\",\"token_type\":\"Bearer\",\"expires_in\":-1}",
        "{\"access_token\":\"t\",\"token_type\":\"Bearer\",\"expires_in\":\"3600x\"}",
        "{\"access_token\":\"t\",\"token_type\":\"Bearer\",\"expires_in\":0}",
        "{\"access_token\":\"t\",\"token_type\":\"Bearer\",\"expires_in\":50}",
        /* over FLB_OAUTH2_MAX_EXPIRES_IN: unsafe for time_t arithmetic */
        "{\"access_token\":\"t\",\"token_type\":\"Bearer\",\"expires_in\":315360001}",
        "{\"access_token\":\"t\",\"token_type\":\"Bearer\",\"expires_in\":999999999999}",
        "{\"access_token\":\"t\",\"token_type\":\"Bearer\",\"expires_in\":18446744073709551615}",
        /* a valid duplicate must not mask a later oversized value */
        "{\"access_token\":\"t\",\"token_type\":\"Bearer\","
        "\"expires_in\":3600,\"expires_in\":999999999999}",
        /* nor a later over-length value stopped before conversion */
        "{\"access_token\":\"t\",\"token_type\":\"Bearer\","
        "\"expires_in\":3600,"
        "\"expires_in\":\"99999999999999999999999999999999\"}"
    };

    for (index = 0; index < (int) (sizeof(payloads) / sizeof(payloads[0])); index++) {
        memset(&ctx, 0, sizeof(ctx));
        populate_parse_ctx(&ctx, "old-token", "OldBearer", 1200);

        ret = flb_oauth2_parse_json_response(payloads[index],
                                             strlen(payloads[index]),
                                             &ctx);

        TEST_CHECK(ret == -1);
        TEST_CHECK(strcmp(ctx.access_token, "old-token") == 0);
        TEST_CHECK(strcmp(ctx.token_type, "OldBearer") == 0);
        TEST_CHECK(ctx.expires_in == 1200);

        destroy_parse_ctx(&ctx);
    }
}

TEST_LIST = {
    {"parse_accepts_valid_response", test_parse_accepts_valid_response},
    {"parse_accepts_max_expires_in", test_parse_accepts_max_expires_in},
    {"parse_rejects_invalid_expires_in", test_parse_rejects_invalid_expires_in},
    { NULL, NULL }
};
