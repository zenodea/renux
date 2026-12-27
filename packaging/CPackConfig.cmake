# For native builds only. Let dpkg-shlibdeps/rpmbuild resolve local ELF dependencies.
file(STRINGS "${CMAKE_CURRENT_LIST_DIR}/../build.zig.zon" version_line REGEX "^ *\\.version = ")
string(REGEX MATCH "[0-9]+\\.[0-9]+\\.[0-9]+" CPACK_PACKAGE_VERSION "${version_line}")
set(CPACK_PACKAGE_NAME renux)
set(CPACK_PACKAGE_FILE_NAME "renux-${CPACK_PACKAGE_VERSION}-x86_64")
set(CPACK_PACKAGE_DESCRIPTION_SUMMARY "Native Linux client for Rex with Browser panes")
set(CPACK_PACKAGE_DESCRIPTION "${CPACK_PACKAGE_DESCRIPTION_SUMMARY}")
set(CPACK_PACKAGING_INSTALL_PREFIX /)
set(CPACK_INSTALL_SCRIPT "${CMAKE_CURRENT_LIST_DIR}/stage.cmake")

set(CPACK_DEBIAN_PACKAGE_MAINTAINER "$ENV{DEBMAINTAINER}")
set(CPACK_DEBIAN_PACKAGE_DEPENDS "chromium, python3 (>= 3.11), glib-networking")
# Graphical Nvim panes need it. The other blocks work without.
set(CPACK_DEBIAN_PACKAGE_RECOMMENDS "python3-msgpack")
set(CPACK_DEBIAN_PACKAGE_SHLIBDEPS ON)
set(CPACK_DEBIAN_FILE_NAME DEB-DEFAULT)

set(CPACK_RPM_PACKAGE_LICENSE "Apache-2.0 AND MIT")
set(CPACK_RPM_PACKAGE_REQUIRES "chromium, python3 >= 3.11, glib-networking")
set(CPACK_RPM_PACKAGE_SUGGESTS "python3-msgpack")
set(CPACK_RPM_FILE_NAME RPM-DEFAULT)
