# Makes media_kit_video's plugin look for libmpv when the app runs. Without
# this, the app only starts on systems with the libmpv version of the build
# machine. See mpv_loader.cc.
if(NOT TARGET media_kit_video_plugin)
  return()
endif()

get_target_property(_plugin_libs media_kit_video_plugin LINK_LIBRARIES)
if(NOT "PkgConfig::mpv" IN_LIST _plugin_libs)
  message(FATAL_ERROR
    "media_kit_video no longer links PkgConfig::mpv (it links: ${_plugin_libs}). "
    "Check how it finds libmpv now and update linux/mpv_loader.")
endif()

pkg_check_modules(AGELAPSE_MPV REQUIRED mpv)

add_library(agelapse_mpv_loader STATIC "mpv_loader.cc")
apply_standard_settings(agelapse_mpv_loader)
set_target_properties(agelapse_mpv_loader PROPERTIES
  POSITION_INDEPENDENT_CODE ON)
target_include_directories(agelapse_mpv_loader PUBLIC ${AGELAPSE_MPV_INCLUDE_DIRS})
target_link_libraries(agelapse_mpv_loader PUBLIC ${CMAKE_DL_LIBS})

# The mpv_* names must stay inside the plugin: exported, libmpv's own calls to
# them could end up here. A function the plugin calls and the loader lacks is a
# link error here, not a crash on a user's computer.
list(REMOVE_ITEM _plugin_libs "PkgConfig::mpv")
list(APPEND _plugin_libs
  agelapse_mpv_loader
  "-Wl,--exclude-libs,libagelapse_mpv_loader.a"
  "-Wl,--no-undefined")
set_target_properties(media_kit_video_plugin PROPERTIES
  LINK_LIBRARIES "${_plugin_libs}")
