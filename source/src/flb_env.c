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

#include <fluent-bit/flb_info.h>
#include <fluent-bit/flb_hash_table.h>
#include <fluent-bit/flb_mem.h>
#include <fluent-bit/flb_log.h>
#include <fluent-bit/flb_str.h>
#include <fluent-bit/flb_env.h>
#include <fluent-bit/flb_file.h>

#include <stdlib.h>

/* Macro for stringifying build metadata */
#define STRINGIFY(x) #x
#define TOSTRING(x) STRINGIFY(x)

/*
 * Maximum nesting depth for default value expansion: every level reserves
 * a sizable stack buffer, so unbounded recursion could exhaust the stack.
 */
#define ENV_MAX_DEFAULT_DEPTH 16

static inline flb_sds_t buf_append(flb_sds_t buf, const char *str, int len)
{
    flb_sds_t tmp;

    tmp = flb_sds_cat(buf, str, len);
    if (!tmp) {
        return NULL;
    }

    return tmp;
}

/* Preset some useful variables */
static int env_preset(struct flb_env *env)
{
    int ret;
    char *buf;
    char tmp[512];

    /*
     * ${HOSTNAME} this variable is very useful to identify records,
     * despite this variable is recognized by the Shell, that does not
     * means that is exposed as a real environment variable, e.g:
     *
     *  1. $ echo $HOSTNAME
     *     monotop
     *  2. $ env | grep HOSTNAME
     *     (nothing)
     */
    buf = getenv("HOSTNAME");
    if (!buf) {
        ret = gethostname(tmp, sizeof(tmp) - 1);
        if (ret == 0) {
            flb_env_set(env, "HOSTNAME", tmp);
        }
    }


    /*
     * ${OS_TYPE} this variable is useful to identify the operating system
     * where the agent is running, if it is not set, we will try to detect
     * it and set it as a default variable.
     */
    buf = getenv("OS_TYPE");
    if (!buf) {
#if defined(FLB_SYSTEM_WINDOWS)
        flb_env_set(env, "OS_TYPE", "windows");
#elif defined(FLB_SYSTEM_MACOS)
        flb_env_set(env, "OS_TYPE", "macos");
#elif defined(FLB_SYSTEM_LINUX)
        flb_env_set(env, "OS_TYPE", "linux");
#else
        flb_env_set(env, "OS_TYPE", "unknown");
#endif
    }

        /*
         * ${AGENT_DISTRO} is a short runtime environment variable with distro metadata.
         * If it is not set, we derive the value from build metadata.
        * This is especially useful for Linux, where we have multiple distros and
        * we want to be able to identify them.
         */
        buf = getenv("AGENT_DISTRO");
    if (!buf) {
#if defined(TELEMETRY_FORGE_AGENT_DISTRO)
        flb_env_set(env, "AGENT_DISTRO", TOSTRING(TELEMETRY_FORGE_AGENT_DISTRO));
#else
        flb_env_set(env, "AGENT_DISTRO", "unknown");
#endif
    }

    /*
         * ${AGENT_PACKAGE_TYPE} is a short runtime environment variable with package metadata.
         * If it is not set, we derive the value from build metadata.
     */
        buf = getenv("AGENT_PACKAGE_TYPE");
    if (!buf) {
#if defined(TELEMETRY_FORGE_AGENT_PACKAGE_TYPE)
        flb_env_set(env, "AGENT_PACKAGE_TYPE", TOSTRING(TELEMETRY_FORGE_AGENT_PACKAGE_TYPE));
#else
        flb_env_set(env, "AGENT_PACKAGE_TYPE", "unknown");
#endif
    }

    /*
         * ${AGENT_VERSION} is a short runtime environment variable with version metadata.
         * If it is not set, we derive the value from build metadata.
     */
        buf = getenv("AGENT_VERSION");
    if (!buf) {
#if defined(TELEMETRY_FORGE_AGENT_VERSION)
        flb_env_set(env, "AGENT_VERSION", TOSTRING(TELEMETRY_FORGE_AGENT_VERSION));
#else
        flb_env_set(env, "AGENT_VERSION", "unknown");
#endif
    }

    return 0;
}

struct flb_env *flb_env_create()
{
    struct flb_env *env;
    struct flb_hash_table *ht;

    env = flb_malloc(sizeof(struct flb_env));
    if (!env) {
        flb_errno();
        return NULL;
    }

    /* Create the hash-table */
    ht = flb_hash_table_create(FLB_HASH_TABLE_EVICT_NONE, FLB_ENV_SIZE, -1);
    if (!ht) {
        flb_free(env);
        return NULL;
    }

    env->warn_unused = FLB_TRUE;
    env->ht = ht;
    env_preset(env);

    return env;
}

void flb_env_destroy(struct flb_env *env)
{
    flb_hash_table_destroy(env->ht);
    flb_free(env);
}

int flb_env_set(struct flb_env *env, const char *key, const char *val)
{
    int id;
    int klen;
    int vlen;
    void *out_buf;
    size_t out_size;
    flb_sds_t fs_buf = NULL;

    /* Get lengths */
    klen = strlen(key);
    vlen = strlen(val);

    /* Check if the variable is a reference to a file */
    if (vlen > 7 && strncmp(val, "file://", 7) == 0) {
        /* skip  the file:// prefix */
        vlen -= 7;
        val += 7;

        /* Check if the file exists */
        if (access(val, R_OK) == -1) {
            flb_error("[env] file %s not found", val);
            return -1;
        }
        /* Read the file content */
        fs_buf = flb_file_read(val);
        if (!fs_buf) {
            flb_error("[env] file %s could not be read", val);
            return -1;
        }

        /* Set the new value */
        val = fs_buf;
        vlen = flb_sds_len(fs_buf);

        /* check if we have an ending \r or \n */
        if (vlen > 0 && (val[vlen - 1] == '\n' || val[vlen - 1] == '\r')) {
            vlen--;
            flb_sds_len_set(fs_buf, vlen);
        }

        /* Check if the file content is empty */
        if (vlen == 0) {
            flb_error("[env] file %s content is empty", val);
            flb_sds_destroy(fs_buf);
            return -1;
        }

        flb_debug("[env] file %s content read propery, length= %d", val, vlen);
    }

    /* Check if the key is already set */
    id = flb_hash_table_get(env->ht, key, klen, &out_buf, &out_size);
    if (id >= 0) {
        /* Remove the old entry */
        flb_hash_table_del(env->ht, key);
    }

    /* Register the new key */
    id = flb_hash_table_add(env->ht, key, klen, (void *) val, vlen);

    if (fs_buf) {
        flb_sds_destroy(fs_buf);
    }

    return id;
}

const char *flb_env_get(struct flb_env *env, const char *key)
{
    int len;
    int ret;
    void *out_buf;
    size_t out_size;

    if (!key) {
        return NULL;
    }

    len = strlen(key);

    /* Try to get the value from the hash table */
    ret = flb_hash_table_get(env->ht, key, len, &out_buf, &out_size);
    if (ret >= 0) {
        return (char *) out_buf;
    }

    /* If it was not found, try to get it from the real environment */
    out_buf = getenv(key);
    if (!out_buf) {
        return NULL;
    }

    if (strlen(out_buf) == 0) {
        return NULL;
    }

    return (char *) out_buf;
}

/*
 * Given a 'value', lookup for variables, if found, return a new composed
 * sds string.
 *
 * Supports bash-style default substitution inside ${...}:
 *   ${name:-word}  — if unset or empty, expand word; do not assign.
 *
 * The default word may contain nested variables, e.g: ${A:-${B}}; they
 * are expanded recursively up to ENV_MAX_DEFAULT_DEPTH levels.
 */
static flb_sds_t env_var_translate(struct flb_env *env, const char *value,
                                   int depth)
{
    int i;
    int len;
    int v_len;
    int e_len;
    int pre_var;
    int nest;
    int have_var = FLB_FALSE;
    const char *env_var = NULL;
    char *p;
    char *v_sep;
    const char *def_val;
    int def_len;
    char *v_start = NULL;
    char *v_end = NULL;
    char tmp[4096];
    flb_sds_t buf;
    flb_sds_t s;
    flb_sds_t def_exp;

    if (!value) {
        return NULL;
    }

    if (depth > ENV_MAX_DEFAULT_DEPTH) {
        flb_error("[env] default value expansion exceeds %i nested levels",
                  ENV_MAX_DEFAULT_DEPTH);
        return NULL;
    }

    len = strlen(value);
    buf = flb_sds_create_size(len);
    if (!buf) {
        return NULL;
    }

    for (i = 0; i < len; i++) {
        v_start = strstr(value + i, "${");
        if (!v_start) {
            break;
        }

        /*
         * Find the matching closing brace for this variable, skipping any
         * nested ${...} expression that may appear inside a default value,
         * e.g: ${A:-${B}}.
         */
        nest = 1;
        v_end = NULL;
        p = v_start + 2;
        while (*p) {
            if (p[0] == '$' && p[1] == '{') {
                nest++;
                p += 2;
                continue;
            }
            if (*p == '}') {
                nest--;
                if (nest == 0) {
                    v_end = p;
                    break;
                }
            }
            p++;
        }

        if (!v_end) {
            break;
        }

        v_start += 2;
        v_len = v_end - v_start;
        if (v_len <= 0 || v_len >= sizeof(tmp)) {
            break;
        }

        /* variable */
        strncpy(tmp, v_start, v_len);
        tmp[v_len] = '\0';
        have_var = FLB_TRUE;
        
        /* Bash-style default value expansion :- */
        v_sep = strstr(tmp, ":");
        def_val = NULL;
        def_len = 0;

        if (v_sep && (v_sep[1] == '-')) {
            def_val = v_sep + 2;
            def_len = strlen(def_val);
            *v_sep = '\0';
        }


        /* Append pre-variable content */
        pre_var = (v_start - 2) - (value + i);
        if (pre_var > 0) {
            s = buf_append(buf, value + i, (v_start - 2) - (value + i));
            if (!s) {
                flb_sds_destroy(buf);
                return NULL;
            }
            if (s != buf) {
                buf = s;
            }
        }

        /* Lookup the variable in our env-hash */
        env_var = flb_env_get(env, tmp);
        /* Skip env if it's empty and have a fallback defined */ 
        if (env_var && !(def_val && strlen(env_var) == 0)) {
            e_len = strlen(env_var);
            s = buf_append(buf, env_var, e_len);
            if (!s) {
                flb_sds_destroy(buf);
                return NULL;
            }
            if (s != buf) {
                buf = s;
            }
        }
        else if (def_val) {
            if (def_len > 0) {
                /*
                 * The default value may contain variables itself, e.g:
                 * ${A:-${B}}; expand them recursively before appending.
                 */
                if (strstr(def_val, "${") != NULL) {
                    def_exp = env_var_translate(env, def_val, depth + 1);
                    if (!def_exp) {
                        flb_sds_destroy(buf);
                        return NULL;
                    }
                    if (flb_sds_len(def_exp) > 0) {
                        s = buf_append(buf, def_exp, flb_sds_len(def_exp));
                        if (!s) {
                            flb_sds_destroy(def_exp);
                            flb_sds_destroy(buf);
                            return NULL;
                        }
                        buf = s;
                    }
                    flb_sds_destroy(def_exp);
                }
                else {
                    s = buf_append(buf, def_val, def_len);
                    if (!s) {
                        flb_sds_destroy(buf);
                        return NULL;
                    }
                    buf = s;
                }
            }
        }
        else if (env->warn_unused == FLB_TRUE) {
            flb_warn("[env] variable ${%s} is used but not set", tmp);
        }
        i += (v_start - (value + i)) + v_len;
    }

    /* Copy the remaining value into our buffer */
    if (v_end) {
        if (have_var == FLB_TRUE && (value + len) - (v_end + 1) > 0) {
            s = buf_append(buf, v_end + 1, (value + len) - (v_end + 1));
            if (!s) {
                flb_sds_destroy(buf);
                return NULL;
            }
            if (s != buf) {
                buf = s;
            }
        }
    }

    if (flb_sds_len(buf) == 0) {
        /*
         * If the output length buffer is zero, it could mean:
         *
         * - just one variable was given and it don't have any value
         * - no variables given (keep original value)
         *
         * In order to avoid problems in the caller, if a variable is null
         * and is the only one content available, return a new empty memory
         * string.
         */
        if (have_var == FLB_TRUE) {
            return flb_sds_copy(buf, "", 0);
        }
        else {
            return flb_sds_copy(buf, value, len);
        }
    }

    return buf;
}

flb_sds_t flb_env_var_translate(struct flb_env *env, const char *value)
{
    return env_var_translate(env, value, 0);
}
