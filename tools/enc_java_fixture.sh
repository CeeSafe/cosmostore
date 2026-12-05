#!/bin/sh
# Writes src/s3/enc_java_fixtures.cee (ADR-0169 slice 1): Iceberg Java 1.10's key metadata, AES-GCM streams and
# encrypted Parquet files; and src/s3/enc_java_delete_fixtures.cee (ADR-0171 slice 1): the delete files its engine
# writes in a table it encrypts, with its findings on reading them back. With tools/iceberg_java's classpath (built
# with Maven as tools/iceberg_java_check.sh does) and its classes.
# usage: MVN=<maven> [MAVEN_REPO=<repository>] tools/enc_java_fixture.sh    (needs a JDK 17+)
set -e
here=$(cd "$(dirname "$0")" && pwd)
repo=${MAVEN_REPO:-$HOME/.m2/repository}
(cd "$here/iceberg_java" && "${MVN:-mvn}" -q -Dmaven.repo.local="$repo" compile dependency:build-classpath \
    -Dmdep.outputFile=target/cp.txt)
work=$(mktemp -d)
cp=$(cat "$here/iceberg_java/target/cp.txt")
cp="$here/iceberg_java/target/classes:$cp"
javac -d "$work" -cp "$cp" "$here/enc_java_fixture/org/apache/iceberg/encryption/EncJavaFixture.java" \
    "$here/enc_java_fixture/org/apache/iceberg/data/EncDeleteProbe.java"
java -cp "$work:$cp" org.apache.iceberg.encryption.EncJavaFixture "$here/../src/s3/enc_java_fixtures.cee"
java -cp "$work:$cp" org.apache.iceberg.data.EncDeleteProbe "$here/../src/s3/enc_java_delete_fixtures.cee"
rm -rf "$work"
echo "wrote src/s3/enc_java_fixtures.cee and src/s3/enc_java_delete_fixtures.cee"
