find_package(Threads REQUIRED)

include_directories(cutest/)

set(UNIT_TESTS_FILES
  pack.c
  output.c
  pipe.c
  sds.c
  sds_list.c
  hmac.c
  crypto.c
  hash.c
  fips.c
  kv.c
  slist.c
  router.c
  router_config.c
  network.c
  unit_sizes.c
  hashtable.c
  http_client.c
  utils.c
  gzip.c
  compression.c
  zstd.c
  random.c
  thread_storage.c
  config_service.c
  config_map.c
  mp.c
  mp_chunk_cobj.c
  input_chunk.c
  input_chunk_routes.c
  input_pause.c
  flb_time.c
  file.c
  csv.c
  multiline.c
  typecast.c
  base64.c
  bucket_queue.c
  downstream.c
  downstream_worker.c
  flb_event_loop.c
  ring_buffer.c
  regex.c
  scheduler.c
  parser_json.c
  parser_ltsv.c
  parser_regex.c
  parser_logfmt.c
  env.c
  log.c
  log_event_decoder.c
  log_event_encoder.c
  processor.c
  processor_conditional.c
  uri.c
  msgpack_append_message.c
  conditionals.c
  endianness.c
  task_map.c
  strptime.c
  plugin_alias.c
  storage_inherit.c
  unicode.c
  opentelemetry.c
  storage_dlq.c
  engine_adaptive_flush.c
  engine_dispatch.c
  search_bulk.c
)

if(FLB_OUT_AZURE_BLOB)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    azure_blob_path.c
    )
endif()

# TLS helpers
if(FLB_TLS)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    upstream_tls.c
    oauth2_jwt.c
    oauth2.c
    )
endif()

# Uses POSIX sockets and threads for its mock server
if(FLB_TLS AND NOT WIN32)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    graphql_client.c
    )
endif()

# Config format
set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    config.c
    config_format.c
    config_format_fluentbit.c
)

if(FLB_HAVE_LIBYAML)
  set(UNIT_TESTS_FILES
      ${UNIT_TESTS_FILES}
      config_format_yaml.c
      )
endif()

if(FLB_PROCESSOR_DEDUP)
  set(UNIT_TESTS_FILES
      ${UNIT_TESTS_FILES}
      record_dedup.c
      )
endif()

if (NOT WIN32)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    gelf.c
    fstore.c
    reload.c
    )
endif()

if(FLB_PARSER)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    parser.c
    )
endif()

if(FLB_STREAM_PROCESSOR)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    stream_processor.c
    )
endif()

if(FLB_RECORD_ACCESSOR)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    record_accessor.c
    cfl_record_accessor.c
    )
endif()

if(FLB_METRICS)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    input_rate_gate.c
    metrics.c
    cumulative_to_delta.c
    )
endif()

if(FLB_HTTP_SERVER)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    http_server.c
    )
endif()

if(FLB_SIGNV4)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    signv4.c
    )
endif()

if(FLB_AVRO_ENCODER)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    avro.c
    )
endif()

if(FLB_AVRO_ENCODER OR FLB_PROTOBUF_ENCODER)
  list(APPEND UNIT_TESTS_FILES kafka_schema_registry.c)
endif()
if(FLB_PROTOBUF_ENCODER)
  list(APPEND UNIT_TESTS_FILES kafka_protobuf.c)
endif()

if(FLB_AWS)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    aws_util.c
    aws_compress.c
    aws_aggregation.c
    aws_credentials.c
    aws_credentials_ec2.c
    aws_credentials_sts.c
    aws_credentials_http.c
    aws_credentials_profile.c
    )
  if(FLB_HAVE_AWS_CREDENTIAL_PROCESS)
    set(UNIT_TESTS_FILES
      ${UNIT_TESTS_FILES}
      aws_credentials_process.c
      )
  endif()
endif()

if(FLB_AWS_ERROR_REPORTER)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    error_reporter.c
    )
endif()

if(FLB_LUAJIT)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    lua.c
    )
endif()

if(FLB_PROCESSOR_LOG_SAMPLING)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    log_sampling.c
    )
endif()

if(FLB_RIPSER)
  set(UNIT_TESTS_FILES
    ${UNIT_TESTS_FILES}
    ripser.c
    )
endif()

if(FLB_IN_OPENTELEMETRY)
  list(APPEND UNIT_TESTS_FILES opentelemetry_protobuf.c)
endif()

if(FLB_IN_COLLECTD)
  list(APPEND UNIT_TESTS_FILES collectd.c)
endif()

if(FLB_PROCESSOR_SAMPLING)
  list(APPEND UNIT_TESTS_FILES processor_sampling.c)
endif()

set(UNIT_TESTS_DATA
  data/fips/disabled.cnf
  data/tls/certificate.pem
  data/tls/private_key.pem
  data/pack/json_single_map_001.json
  data/pack/json_single_map_002.json
  data/parser/json.conf
  data/parser/regex.conf
  data/input_chunk/log/a_thousand_plus_one_bytes.log
  data/input_chunk/log/test_buffer_valid.log
  data/opentelemetry/logs.json
  data/opentelemetry/metrics.json
  )

set(FLB_TESTS_DATA_PATH ${CMAKE_CURRENT_SOURCE_DIR}/)
configure_file(
  "${CMAKE_CURRENT_SOURCE_DIR}/flb_tests_internal.h.in"
  "${CMAKE_CURRENT_SOURCE_DIR}/flb_tests_internal.h"
  )

# Move data files to the path the test binaries can find them
macro(FLB_TEST_COPY_DATA path)
  configure_file(${path} ${CMAKE_CURRENT_BINARY_DIR}/${path} COPYONLY)
endmacro()

foreach(test_data ${UNIT_TESTS_DATA})
  FLB_TEST_COPY_DATA(${test_data})
endforeach()

# Tests that replace library functions with -Wl,--wrap to inject failures.
# The wrap only applies to calls resolved at link time, so these tests link
# the static library. They are only built on Linux, when the linker accepts
# --wrap; otherwise the fault injection cases are left out.
set(FLB_TESTS_INTERNAL_WRAP "")
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  include(CheckCSourceCompiles)
  set(CMAKE_REQUIRED_LIBRARIES "-Wl,--wrap=flb_test_wrap_probe")
  check_c_source_compiles("
    int flb_test_wrap_probe(void) { return 1; }
    int __wrap_flb_test_wrap_probe(void) { return 0; }
    int main(void) { return flb_test_wrap_probe(); }"
    FLB_TESTS_LINKER_HAS_WRAP)
  unset(CMAKE_REQUIRED_LIBRARIES)
endif()
if(FLB_TESTS_LINKER_HAS_WRAP)
  set(FLB_TESTS_INTERNAL_WRAP
    flb-it-env
    flb-it-hashtable
    flb-it-mp
    flb-it-oauth2
    flb-it-processor_sampling
    flb-it-ring_buffer)
endif()

# Prepare list of unit tests function
function(prepare_unit_tests TEST_PREFIX SOURCEFILES)
  foreach(source_file ${SOURCEFILES})
    get_filename_component(source_file_we ${source_file} NAME_WE)
    set(source_file_we ${TEST_PREFIX}${source_file_we})
    if(FLB_WITHOUT_${source_file_we})
      message("Skipping test ${source_file_we}")
    else()
      add_executable(
        ${source_file_we}
        ${source_file}
        )
      add_sanitizers(${source_file_we})

      if(FLB_JEMALLOC)
        target_link_libraries(${source_file_we} ${JEMALLOC_LIBRARIES} ${CMAKE_THREAD_LIBS_INIT})
      else()
        target_link_libraries(${source_file_we} ${CMAKE_THREAD_LIBS_INIT})
      endif()

      if(FLB_AWS)
        target_link_libraries(${source_file_we} flb-aws)
      endif()

      if(FLB_OUT_AZURE_BLOB AND
         "${source_file_we}" STREQUAL "flb-it-azure_blob_path" AND
         "${FLB_TEST_LINK_LIBRARY}" STREQUAL "fluent-bit-static")
        target_link_libraries(${source_file_we} flb-plugin-out_azure_blob)
      endif()

      if(FLB_STREAM_PROCESSOR)
        target_link_libraries(${source_file_we} flb-sp)
      endif()

      if("${source_file_we}" IN_LIST FLB_TESTS_INTERNAL_WRAP)
        target_link_libraries(${source_file_we} fluent-bit-static cfl-static)
      else()
        target_link_libraries(${source_file_we} ${FLB_TEST_LINK_LIBRARY} cfl-static)
      endif()

      if(FLB_AVRO_ENCODER)
        target_link_libraries(${source_file_we} avro-static jansson)
      endif()

      add_test(NAME ${source_file_we}
              COMMAND ${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${source_file_we}
              WORKING_DIRECTORY ${CMAKE_HOME_DIRECTORY}/build)
      set_tests_properties(${source_file_we} PROPERTIES LABELS "internal")
    endif()
  endforeach()
endfunction(prepare_unit_tests)

prepare_unit_tests(flb-it- "${UNIT_TESTS_FILES}")

# Fault injection for flb_env_set_extended()
if(TARGET flb-it-env AND "flb-it-env" IN_LIST FLB_TESTS_INTERNAL_WRAP)
  target_compile_definitions(flb-it-env PRIVATE FLB_TEST_ENV_WRAP)
  target_link_libraries(flb-it-env
    "-Wl,--wrap=flb_sds_create"
    "-Wl,--wrap=flb_hash_table_add")
endif()

# Fault injection for the value copy of a hash table replacement. The
# bundled jemalloc is built without a symbol prefix on Linux, so it provides
# malloc() itself and the wrap also applies to jemalloc builds.
if(TARGET flb-it-hashtable AND "flb-it-hashtable" IN_LIST FLB_TESTS_INTERNAL_WRAP)
  target_compile_definitions(flb-it-hashtable PRIVATE
    FLB_TEST_HASH_TABLE_WRAP_MALLOC)
  target_link_libraries(flb-it-hashtable "-Wl,--wrap=malloc")
endif()

# Lock tracking and fault injection for flb_oauth2_create_from_config()
if(TARGET flb-it-oauth2 AND "flb-it-oauth2" IN_LIST FLB_TESTS_INTERNAL_WRAP)
  target_compile_definitions(flb-it-oauth2 PRIVATE FLB_TEST_OAUTH2_WRAP_LOCK)
  target_link_libraries(flb-it-oauth2
    "-Wl,--wrap=flb_lock_init"
    "-Wl,--wrap=flb_lock_destroy")
endif()

# Fault injection for flb_ring_buffer_create()
if(TARGET flb-it-ring_buffer AND "flb-it-ring_buffer" IN_LIST FLB_TESTS_INTERNAL_WRAP)
  target_compile_definitions(flb-it-ring_buffer PRIVATE
    FLB_TEST_RING_BUFFER_WRAP_MUTEX)
  target_link_libraries(flb-it-ring_buffer
    "-Wl,--wrap=pthread_mutex_init")
endif()

# Fault injection for the tail sampling reconciliation
if(TARGET flb-it-processor_sampling AND
   "flb-it-processor_sampling" IN_LIST FLB_TESTS_INTERNAL_WRAP)
  target_compile_definitions(flb-it-processor_sampling PRIVATE
    FLB_TEST_SAMPLING_WRAP)
  target_link_libraries(flb-it-processor_sampling
    "-Wl,--wrap=ctr_instrumentation_scope_create"
    "-Wl,--wrap=ctr_attributes_destroy"
    "-Wl,--wrap=flb_input_trace_append_skip_processor_stages")
endif()

# Fault injection for flb_mp_object_to_cfl()
if(TARGET flb-it-mp AND "flb-it-mp" IN_LIST FLB_TESTS_INTERNAL_WRAP)
  target_compile_definitions(flb-it-mp PRIVATE FLB_TEST_MP_WRAP_CFL)
  target_link_libraries(flb-it-mp
    "-Wl,--wrap=cfl_variant_create_from_kvlist"
    "-Wl,--wrap=cfl_container_adopt_variant"
    "-Wl,--wrap=cfl_kvlist_destroy")
endif()

if(TARGET flb-it-engine_dispatch)
  target_include_directories(flb-it-engine_dispatch PRIVATE
    ${PROJECT_SOURCE_DIR}/lib/chunkio/deps)
endif()

option(FLB_TESTS_FIPS_ENABLED "Run tests that require an installed OpenSSL FIPS provider" OFF)
if(TARGET flb-it-fips)
  if(FLB_OUT_S3)
    target_compile_definitions(flb-it-fips PRIVATE FLB_TEST_FIPS_S3)
  endif()

  set(FLB_TEST_FIPS_DISABLED_CONFIG
      "${CMAKE_CURRENT_BINARY_DIR}/data/fips/disabled.cnf")
  set(FLB_TEST_FIPS_MISSING_MODULES
      "${CMAKE_CURRENT_BINARY_DIR}/data/fips/missing-modules")
  set(FLB_TEST_FIPS_UNAVAILABLE_ENV
      "FLB_TEST_FIPS_MODE=unavailable"
      "OPENSSL_CONF=${FLB_TEST_FIPS_DISABLED_CONFIG}"
      "OPENSSL_MODULES=${FLB_TEST_FIPS_MISSING_MODULES}")
  set(FLB_TEST_FIPS_DISABLED_ENV
      "FLB_TEST_FIPS_MODE=disabled"
      "OPENSSL_CONF=${FLB_TEST_FIPS_DISABLED_CONFIG}"
      "OPENSSL_MODULES=${FLB_TEST_FIPS_MISSING_MODULES}")

  set_tests_properties(flb-it-fips PROPERTIES
    ENVIRONMENT "${FLB_TEST_FIPS_DISABLED_ENV}")

  add_test(NAME flb-it-fips-unavailable
    COMMAND $<TARGET_FILE:flb-it-fips>)
  set_tests_properties(flb-it-fips-unavailable PROPERTIES
    LABELS "internal"
    ENVIRONMENT "${FLB_TEST_FIPS_UNAVAILABLE_ENV}")

  if(FLB_TESTS_FIPS_ENABLED)
    add_test(NAME flb-it-fips-enabled
      COMMAND $<TARGET_FILE:flb-it-fips>)
    set_tests_properties(flb-it-fips-enabled PROPERTIES
      LABELS "internal"
      ENVIRONMENT "FLB_TEST_FIPS_MODE=enabled")

    add_test(NAME flb-it-fips-preenabled
      COMMAND $<TARGET_FILE:flb-it-fips>)
    set_tests_properties(flb-it-fips-preenabled PROPERTIES
      LABELS "internal"
      ENVIRONMENT "FLB_TEST_FIPS_MODE=preenabled")
  endif()
endif()

if(FLB_METRICS AND FLB_PROCESSOR_CUMULATIVE_TO_DELTA)
  set(CUMULATIVE_TO_DELTA_PLUGIN_DIR
    ${PROJECT_SOURCE_DIR}/plugins/processor_cumulative_to_delta)
  set(CUMULATIVE_TO_DELTA_CORE_SOURCE
    ${CUMULATIVE_TO_DELTA_PLUGIN_DIR}/cumulative_to_delta_core.c)

  target_sources(flb-it-cumulative_to_delta PRIVATE
    ${CUMULATIVE_TO_DELTA_CORE_SOURCE})
  target_include_directories(flb-it-cumulative_to_delta PRIVATE
    ${CUMULATIVE_TO_DELTA_PLUGIN_DIR})
endif()

if(FLB_AVRO_ENCODER OR FLB_PROTOBUF_ENCODER)
  target_link_libraries(flb-it-kafka_schema_registry jansson)
  target_sources(flb-it-kafka_schema_registry PRIVATE
    ${PROJECT_SOURCE_DIR}/plugins/out_kafka/kafka_schema_registry.c)
  target_include_directories(flb-it-kafka_schema_registry PRIVATE
    ${PROJECT_SOURCE_DIR}/plugins/out_kafka)
  if(DEFINED KAFKA_INCLUDEDIR)
    target_include_directories(flb-it-kafka_schema_registry PRIVATE
      ${KAFKA_INCLUDEDIR}/librdkafka)
  endif()
endif()

if(FLB_TESTS_INTERNAL_FUZZ)
  add_subdirectory(fuzzers)
endif()

if(FLB_PROTOBUF_ENCODER)
  foreach(test_target flb-it-kafka_schema_registry flb-it-kafka_protobuf)
    target_sources(${test_target} PRIVATE ${PROJECT_SOURCE_DIR}/plugins/out_kafka/kafka_protobuf.cpp)
    target_include_directories(${test_target} PRIVATE ${PROJECT_SOURCE_DIR}/plugins/out_kafka)
    target_compile_features(${test_target} PRIVATE cxx_std_11)
    target_link_libraries(${test_target} protobuf::libprotobuf protobuf::libprotoc)
  endforeach()
endif()
