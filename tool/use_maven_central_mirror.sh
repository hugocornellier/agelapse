#!/usr/bin/env bash
# CI only: makes Gradle download from Google's public copy of Maven Central.
#
# Maven Central answers some GitHub runners with "429 Too Many Requests", and
# then every retry against it fails as well. The Android build steps call this
# before a retry, so a first attempt that works is not affected.
set -euo pipefail

init_dir="${GRADLE_USER_HOME:-$HOME/.gradle}/init.d"
mkdir -p "$init_dir"
cat > "$init_dir/maven-central-mirror.gradle" <<'GRADLE'
def mirror = 'https://maven-central.storage-download.googleapis.com/maven2/'
def central = ['repo.maven.apache.org', 'repo1.maven.org']

def useMirror = { repositories ->
    repositories.withType(MavenArtifactRepository).configureEach { repo ->
        if (repo.url?.host in central) repo.url = mirror
    }
}

beforeSettings { settings ->
    // The Gradle Plugin Portal redirects to Maven Central for files it does not
    // host itself, so the copy has to be asked before the portal.
    settings.pluginManagement.repositories.maven { url = mirror }
    useMirror(settings.pluginManagement.repositories)
    useMirror(settings.dependencyResolutionManagement.repositories)
}

settingsEvaluated { settings ->
    // Gradle only searches the portal by default while no repository is
    // declared, and the one added above counts as declared.
    if (settings.pluginManagement.repositories.size() == 1) {
        settings.pluginManagement.repositories.gradlePluginPortal()
    }
}

beforeProject { project ->
    useMirror(project.buildscript.repositories)
    useMirror(project.repositories)
}
GRADLE
echo "Gradle now downloads from Google's copy of Maven Central."
