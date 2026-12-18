# Immuch360: the download of the OpenXR loader of the headset view (IMMUCH360-NOTE.md, patch 15) at configure time,
# tried again after a failure, as the libmpv and ANGLE archives of media_kit_libs_windows_video are
# (download_and_verify.cmake there).
#
#   media_kit_video_download(URL SHA256 LOCATION)
#
# An archive already at LOCATION with the SHA-256 given is kept; one with another SHA-256 is deleted. Otherwise the
# archive is downloaded next to LOCATION (LOCATION.part), TLS verified, and its SHA-256 checked after each attempt: only
# an archive with the right SHA-256 takes the name LOCATION, so that a download cut short or an error page of the server
# never stays behind as the archive. A failed attempt (an error of the transfer, or another SHA-256) is reported as a
# warning and tried again after a pause, IMMUCH360_DOWNLOAD_ATTEMPTS attempts in all (4 by default), the pause starting
# at IMMUCH360_DOWNLOAD_PAUSE seconds (10 by default) and doubling after each attempt: one network cut while GitHub's
# release answers no longer stops the Windows build (the desktop workflow of the app lost its Windows job to "Could not
# connect to server" on 18 December 2026, run 50371779099). Both may be CMake variables or environment variables, the
# names the libmpv and ANGLE downloads read. After the last attempt the configure stops with every attempt and its
# reason.
function(media_kit_video_download url sha256 location)
  string(TOLOWER "${sha256}" sha256)
  if(EXISTS "${location}")
    file(SHA256 "${location}" have)
    if(have STREQUAL sha256)
      return()
    endif()
    file(REMOVE "${location}")
    message(STATUS "media_kit: ${location} is not the archive expected (SHA-256 ${have}): downloaded again")
  endif()

  set(attempts 4)
  if(DEFINED IMMUCH360_DOWNLOAD_ATTEMPTS)
    set(attempts "${IMMUCH360_DOWNLOAD_ATTEMPTS}")
  elseif(DEFINED ENV{IMMUCH360_DOWNLOAD_ATTEMPTS})
    set(attempts "$ENV{IMMUCH360_DOWNLOAD_ATTEMPTS}")
  endif()
  set(pause 10)
  if(DEFINED IMMUCH360_DOWNLOAD_PAUSE)
    set(pause "${IMMUCH360_DOWNLOAD_PAUSE}")
  elseif(DEFINED ENV{IMMUCH360_DOWNLOAD_PAUSE})
    set(pause "$ENV{IMMUCH360_DOWNLOAD_PAUSE}")
  endif()
  if(NOT attempts MATCHES "^[1-9][0-9]*$" OR NOT pause MATCHES "^[0-9]+$")
    message(FATAL_ERROR "IMMUCH360_DOWNLOAD_ATTEMPTS (${attempts}) must be a number above 0 and "
      "IMMUCH360_DOWNLOAD_PAUSE (${pause}) a number of seconds")
  endif()

  set(part "${location}.part")
  set(failures "")
  foreach(attempt RANGE 1 ${attempts})
    message(STATUS "media_kit: downloading ${url} (attempt ${attempt} of ${attempts})")
    file(REMOVE "${part}")
    file(DOWNLOAD "${url}" "${part}" STATUS status TLS_VERIFY ON INACTIVITY_TIMEOUT 120)
    list(GET status 0 code)
    list(GET status 1 text)
    if(code EQUAL 0)
      file(SHA256 "${part}" have)
      if(have STREQUAL sha256)
        file(RENAME "${part}" "${location}")
        return()
      endif()
      file(SIZE "${part}" size)
      set(reason "SHA-256 ${have} of ${size} bytes, ${sha256} expected")
    else()
      set(reason "download error ${code}, ${text}")
    endif()
    file(REMOVE "${part}")
    list(APPEND failures "attempt ${attempt}: ${reason}")
    if(attempt LESS attempts)
      message(WARNING "media_kit: attempt ${attempt} of ${attempts} to download ${url} failed (${reason}): trying "
        "again in ${pause} seconds.")
      if(pause GREATER 0)
        execute_process(COMMAND "${CMAKE_COMMAND}" -E sleep "${pause}")
      endif()
      math(EXPR pause "${pause} * 2")
    endif()
  endforeach()

  list(JOIN failures "\n  " report)
  message(FATAL_ERROR "media_kit: ${url} could not be downloaded with its SHA-256 in ${attempts} attempts:\n  "
    "${report}")
endfunction()
