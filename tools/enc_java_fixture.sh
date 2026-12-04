#!/bin/sh
# Writes src/s3/enc_java_fixtures.cee (ADR-0169 slice 1): Iceberg Java 1.10's key metadata, AES-GCM streams and
# encrypted Parquet files, with tools/iceberg_java's classpath (built with Maven as tools/iceberg_java_check.sh does).
# usage: MVN=<maven> [MAVEN_REPO=<repository>] tools/enc_java_fixture.sh    (needs a JDK 17+)
set -e
here=$(cd "$(dirname "$0")" && pwd)
repo=${MAVEN_REPO:-$HOME/.m2/repository}
(cd "$here/iceberg_java" && "${MVN:-mvn}" -q -Dmaven.repo.local="$repo" compile dependency:build-classpath \
    -Dmdep.outputFile=target/cp.txt)
work=$(mktemp -d)
cp=$(cat "$here/iceberg_java/target/cp.txt")
javac -d "$work" -cp "$cp" "$here/enc_java_fixture/org/apache/iceberg/encryption/EncJavaFixture.java"
java -cp "$work:$cp" org.apache.iceberg.encryption.EncJavaFixture "$here/../src/s3/enc_java_fixtures.cee"
rm -rf "$work"
echo "wrote src/s3/enc_java_fixtures.cee"
