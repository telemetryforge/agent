#!/usr/bin/env bats

load "$HELPERS_ROOT/test-helpers.bash"
ensure_variables_set BATS_SUPPORT_ROOT BATS_ASSERT_ROOT BATS_FILE_ROOT FLUENT_BIT_BINARY

load "$BATS_SUPPORT_ROOT/load.bash"
load "$BATS_ASSERT_ROOT/load.bash"
load "$BATS_FILE_ROOT/load.bash"
load "$HELPERS_ROOT/plugin-helpers.bash"

# bats file_tags=integration,plugins

# Per-plugin smoke tests for filter plugins: a dummy input is passed through
# each filter and the (possibly modified) record is asserted on stdout.
# Filters requiring external services (kubernetes, aws, ecs, llm_tag) are
# validated via --dry-run.

teardown() {
    if [[ -n "${SKIP_TEARDOWN:-}" ]]; then
        echo "Skipping teardown"
    else
        stopFluentBit
    fi
}

DUMMY=(-i dummy -t smoke -p 'dummy={"filter_key":"filter-smoke"}')

@test "filter: grep passes matching records" {
    runPipelineAndExpect "filter-smoke" 20 "${DUMMY[@]}" \
        -F grep -m smoke -p "regex=filter_key filter-smoke" \
        -o stdout -m smoke
}

@test "filter: modify adds a key" {
    runPipelineAndExpect "modify_added" 20 "${DUMMY[@]}" \
        -F modify -m smoke -p "Add=modify_added yes" \
        -o stdout -m smoke
}

@test "filter: record_modifier adds a record" {
    runPipelineAndExpect "rm_added" 20 "${DUMMY[@]}" \
        -F record_modifier -m smoke -p "Record=rm_added yes" \
        -o stdout -m smoke
}

@test "filter: nest nests keys under a map" {
    runPipelineAndExpect "nested_under" 20 "${DUMMY[@]}" \
        -F nest -m smoke -p Operation=nest -p "Wildcard=filter_*" \
           -p Nest_under=nested_under \
        -o stdout -m smoke
}

@test "filter: parser parses a json field" {
    runPipelineAndExpect "parsed_inner" 20 \
        -R "$BATS_TEST_DIRNAME/resources/parsers.conf" \
        -i dummy -t parsersmoke -p 'dummy={"data":"{\"parsed_inner\":\"yes\"}"}' \
        -F parser -m parsersmoke -p Key_Name=data -p Parser=smoke_json \
        -o stdout -m parsersmoke
}

@test "filter: rewrite_tag re-emits under a new tag" {
    runPipelineAndExpect "\[0\] rewritten:" 25 "${DUMMY[@]}" \
        -F rewrite_tag -m smoke -p "Rule=\$filter_key ^(filter-smoke)$ rewritten false" \
        -o stdout -m rewritten
}

@test "filter: throttle passes records under the rate limit" {
    runPipelineAndExpect "filter-smoke" 20 "${DUMMY[@]}" \
        -F throttle -m smoke -p Rate=1000 -p Window=5 -p Interval=1s \
        -o stdout -m smoke
}

@test "filter: type_converter converts field types" {
    runPipelineAndExpect "converted_key" 20 \
        -i dummy -t tcsmoke -p 'dummy={"num_str":"123"}' \
        -F type_converter -m tcsmoke -p "str_key=num_str converted_key int" \
        -o stdout -m tcsmoke
}

@test "filter: expect validates keys exist" {
    runPipelineAndExpect "filter-smoke" 20 "${DUMMY[@]}" \
        -F expect -m smoke -p "key_exists=filter_key" -p action=warn \
        -o stdout -m smoke
}

@test "filter: lua executes an inline script" {
    runPipelineAndExpect "lua_added" 20 "${DUMMY[@]}" \
        -F lua -m smoke -p call=cb \
        -p "code=function cb(tag, ts, record) record['lua_added']='yes' return 1, ts, record end" \
        -o stdout -m smoke
}

@test "filter: multiline passes records through" {
    runPipelineAndExpect "filter-smoke" 30 "${DUMMY[@]}" \
        -F multiline -m smoke -p multiline.parser=go -p debug_flush=false \
        -o stdout -m smoke
}

@test "filter: log_to_metrics derives metrics from logs" {
    runPipelineAndExpect "smoke_log_counter" 30 "${DUMMY[@]}" \
        -F log_to_metrics -m smoke -p metric_mode=counter \
           -p metric_name=smoke_log_counter -p metric_description=smoke \
           -p tag=logmetrics \
        -o stdout -m logmetrics
}

@test "filter: sysinfo enriches with host information" {
    runPipelineAndExpect "sys_hostname" 20 "${DUMMY[@]}" \
        -F sysinfo -m smoke -p hostname_key=sys_hostname \
        -o stdout -m smoke
}

@test "filter: stdout prints records at filter stage" {
    # filter_stdout does not flush its prints: bounded run, assert at exit
    runPipelineBoundedAndExpect "filter-smoke" 8 "${DUMMY[@]}" \
        -F stdout -m smoke \
        -o null -m smoke
}

# External-service filters: validate plugin resolution and configuration
# loading only.

@test "filter: kubernetes validates configuration" {
    assertDryRunOk -i dummy -F kubernetes -m '*' \
        -p kube_url=https://127.0.0.1:6443 -p tls.verify=off -o null
}

@test "filter: aws validates configuration" {
    assertDryRunOk -i dummy -F aws -m '*' -p imds_version=v2 -o null
}

@test "filter: ecs validates configuration" {
    assertDryRunOk -i dummy -F ecs -m '*' -p "ADD=ecs_smoke \$ClusterName" -o null
}

@test "filter: llm_tag validates configuration" {
    assertDryRunOk -i dummy -F llm_tag -m '*' \
        -p model_api_key=smoke -o null
}
