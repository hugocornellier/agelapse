// Finds libmpv when the app runs, instead of binding the app to one libmpv
// version when it is built.
//
// media_kit_video's plugin calls seven libmpv functions. Linked the normal way,
// the plugin (and with it the app, which loads every plugin before main) asks
// the system for the exact library name of the build machine: libmpv.so.1 when
// built on Ubuntu 22.04, libmpv.so.2 when built on Debian 12 or newer. The app
// then does not start on a system that has the other one, or none.
//
// The seven functions below take the place of libmpv for the plugin. Each one
// passes its call on to the libmpv found on the system. media_kit's Dart side
// finds libmpv the same way (native_library.dart), and the names and their
// order are the same here, so that both sides use the same copy: the player
// handle the plugin receives was made by the copy the Dart side opened.
//
// Both libmpv versions work: the functions, and the parts of the structs the
// plugin uses, are the same in client API 1.x and 2.x.

#include <dlfcn.h>
#include <mpv/client.h>
#include <mpv/render.h>

#include <cstdlib>
#include <initializer_list>

namespace {

void* OpenLibmpv() {
  const char* from_env = std::getenv("LIBMPV_LIBRARY_PATH");
  if (from_env != nullptr) {
    void* library = dlopen(from_env, RTLD_LAZY | RTLD_LOCAL);
    if (library != nullptr) return library;
  }
  for (const char* name : {"libmpv.so", "libmpv.so.2", "libmpv.so.1"}) {
    void* library = dlopen(name, RTLD_LAZY | RTLD_LOCAL);
    if (library != nullptr) return library;
  }
  return nullptr;
}

void* Libmpv() {
  // Opened once and kept open: the plugin may be called on several threads,
  // and C++ makes the first use of a local static safe.
  static void* const library = OpenLibmpv();
  return library;
}

template <typename Function>
Function Find(const char* name) {
  if (Libmpv() == nullptr) return nullptr;
  return reinterpret_cast<Function>(dlsym(Libmpv(), name));
}

}  // namespace

// Defines `real`, the function of the same name in the system's libmpv, or
// null when there is none. Without a libmpv the Dart side cannot make a player,
// so the plugin never gets this far; the fallbacks only keep a call harmless.
#define AGELAPSE_REAL(function) \
  static const auto real = Find<decltype(&function)>(#function)

extern "C" {

int mpv_set_option_string(mpv_handle* ctx, const char* name, const char* data) {
  AGELAPSE_REAL(mpv_set_option_string);
  return real == nullptr ? MPV_ERROR_UNINITIALIZED : real(ctx, name, data);
}

int mpv_get_property(mpv_handle* ctx, const char* name, mpv_format format,
                     void* data) {
  AGELAPSE_REAL(mpv_get_property);
  return real == nullptr ? MPV_ERROR_UNINITIALIZED
                         : real(ctx, name, format, data);
}

void mpv_free_node_contents(mpv_node* node) {
  AGELAPSE_REAL(mpv_free_node_contents);
  if (real != nullptr) real(node);
}

int mpv_render_context_create(mpv_render_context** res, mpv_handle* mpv,
                              mpv_render_param* params) {
  AGELAPSE_REAL(mpv_render_context_create);
  return real == nullptr ? MPV_ERROR_UNINITIALIZED : real(res, mpv, params);
}

void mpv_render_context_set_update_callback(mpv_render_context* ctx,
                                            mpv_render_update_fn callback,
                                            void* callback_ctx) {
  AGELAPSE_REAL(mpv_render_context_set_update_callback);
  if (real != nullptr) real(ctx, callback, callback_ctx);
}

int mpv_render_context_render(mpv_render_context* ctx,
                              mpv_render_param* params) {
  AGELAPSE_REAL(mpv_render_context_render);
  return real == nullptr ? MPV_ERROR_UNINITIALIZED : real(ctx, params);
}

void mpv_render_context_free(mpv_render_context* ctx) {
  AGELAPSE_REAL(mpv_render_context_free);
  if (real != nullptr) real(ctx);
}

}  // extern "C"
