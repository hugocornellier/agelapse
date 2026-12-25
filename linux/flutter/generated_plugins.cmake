#
# Generated file, do not edit.
#

list(APPEND FLUTTER_PLUGIN_LIST
  camera_desktop
  desktop_drop
  fast_thumbnail
  file_selector_linux
  flutter_avif_linux
  cat_detection
  dog_detection
  face_detection_tflite
  flutter_timezone
  heic_native
  media_kit_libs_linux
  pose_detection
  url_launcher_linux
  media_kit_video
)

list(APPEND FLUTTER_FFI_PLUGIN_LIST
  flutter_litert
  jni
)

set(PLUGIN_BUNDLED_LIBRARIES)

foreach(plugin ${FLUTTER_PLUGIN_LIST})
  add_subdirectory(flutter/ephemeral/.plugin_symlinks/${plugin}/linux plugins/${plugin})
  target_link_libraries(${BINARY_NAME} PRIVATE ${plugin}_plugin)
  list(APPEND PLUGIN_BUNDLED_LIBRARIES $<TARGET_FILE:${plugin}_plugin>)
  list(APPEND PLUGIN_BUNDLED_LIBRARIES ${${plugin}_bundled_libraries})
endforeach(plugin)

foreach(ffi_plugin ${FLUTTER_FFI_PLUGIN_LIST})
  add_subdirectory(flutter/ephemeral/.plugin_symlinks/${ffi_plugin}/linux plugins/${ffi_plugin})
  list(APPEND PLUGIN_BUNDLED_LIBRARIES ${${ffi_plugin}_bundled_libraries})
endforeach(ffi_plugin)
