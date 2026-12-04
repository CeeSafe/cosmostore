#!/bin/sh
# Writes src/s3/dv_java_fixtures.cee (ADR-0165 §1): deletion vectors and a Puffin file as Iceberg Java 1.10 writes them.
# Iceberg's classpath is tools/iceberg_java's, built with Maven as tools/iceberg_java_check.sh builds it.
# usage: MVN=<maven> [MAVEN_REPO=<repository>] tools/dv_java_fixture.sh    (needs a JDK 17+)
set -e
here=$(cd "$(dirname "$0")" && pwd)
repo=${MAVEN_REPO:-$HOME/.m2/repository}
(cd "$here/iceberg_java" && "${MVN:-mvn}" -q -Dmaven.repo.local="$repo" compile dependency:build-classpath \
    -Dmdep.outputFile=target/cp.txt)
work=$(mktemp -d)
cp=$(cat "$here/iceberg_java/target/cp.txt")
javac -d "$work" -cp "$cp" "$here/dv_java_fixture/org/apache/iceberg/deletes/DvJavaFixture.java"
java -cp "$work:$cp" org.apache.iceberg.deletes.DvJavaFixture "$here/../src/s3/dv_java_fixtures.cee"
rm -rf "$work"
echo "wrote src/s3/dv_java_fixtures.cee"
