#!/bin/sh
# Writes src/s3/wrapped_java_fixtures.cee (ADR-0173 slice 1): a table Iceberg Java 1.12's engine encrypts with
# KMS-wrapped keys, with tools/iceberg_java12's classpath and classes (built with Maven).
# usage: MVN=<maven> [MAVEN_REPO=<repository>] tools/wrapped_java_fixture.sh    (needs a JDK 17+)
set -e
here=$(cd "$(dirname "$0")" && pwd)
repo=${MAVEN_REPO:-$HOME/.m2/repository}
(cd "$here/iceberg_java12" && "${MVN:-mvn}" -q -Dmaven.repo.local="$repo" compile dependency:build-classpath \
    -Dmdep.outputFile=target/cp.txt)
work=$(mktemp -d)
cp="$here/iceberg_java12/target/classes:$(cat "$here/iceberg_java12/target/cp.txt")"
javac -d "$work" -cp "$cp" "$here/wrapped_java_fixture/org/apache/iceberg/WrappedFixture.java"
java -cp "$work:$cp" org.apache.iceberg.WrappedFixture "$here/../src/s3/wrapped_java_fixtures.cee"
rm -rf "$work"
echo "wrote src/s3/wrapped_java_fixtures.cee"
