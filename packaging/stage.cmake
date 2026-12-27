if(NOT CPACK_TEMPORARY_DIRECTORY OR NOT IS_ABSOLUTE "$ENV{RENUX_PREFIX}")
    message(FATAL_ERROR "Run CPack with RENUX_PREFIX set to an absolute path")
endif()
if(CPACK_GENERATOR STREQUAL "DEB")
    find_program(SHLIBDEPS dpkg-shlibdeps REQUIRED)
endif()
execute_process(
    COMMAND "${CMAKE_CURRENT_LIST_DIR}/../scripts/package-linux.py" --native
            "$ENV{RENUX_PREFIX}" "${CPACK_TEMPORARY_DIRECTORY}/usr"
    COMMAND_ERROR_IS_FATAL ANY)
