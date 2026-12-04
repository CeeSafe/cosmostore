package org.apache.iceberg.deletes;

import java.io.File;
import java.io.PrintStream;
import java.nio.ByteBuffer;
import java.nio.file.Files;
import java.util.List;
import java.util.Map;
import org.apache.iceberg.MetadataColumns;
import org.apache.iceberg.puffin.Blob;
import org.apache.iceberg.puffin.BlobMetadata;
import org.apache.iceberg.puffin.Puffin;
import org.apache.iceberg.puffin.PuffinWriter;

/**
 * Writes src/s3/dv_java_fixtures.cee (cosmostore ADR-0165 §1): deletion vectors as Iceberg Java 1.10 serializes them
 * ({@code BitmapPositionDeleteIndex.serialize}, which run-optimizes its bitmaps first), and a Puffin file of two of
 * them as {@code BaseDVFileWriter} writes it. In this package for the index's constructor, which is not public.
 *
 * <p>usage: java -cp tools/dv_java_fixture:CLASSPATH org.apache.iceberg.deletes.DvJavaFixture OUT.cee (see
 * tools/dv_java_fixture.sh)
 */
public class DvJavaFixture {
  /** Arrays only: Java's bytes and cosmostore's are then the same. */
  static final long[] SCATTERED = {0, 3, 5, 70000, 131071, (1L << 32) + 9, (7L << 32) + 65535};

  /** One container of 5000 values, every other one: a bitmap, as no run is longer than one value. */
  static long[] dense() {
    long[] out = new long[5000];
    for (int i = 0; i < out.length; i++) {
      out[i] = 2L * i;
    }
    return out;
  }

  /** A long range: Java writes it as a run container, cosmostore as a bitmap. */
  static long[] ranged() {
    long[] out = new long[20000];
    for (int i = 0; i < out.length; i++) {
      out[i] = 100 + i;
    }
    return out;
  }

  static ByteBuffer blob(long[] positions) {
    BitmapPositionDeleteIndex index = new BitmapPositionDeleteIndex();
    for (long p : positions) {
      index.delete(p);
    }
    return index.serialize();
  }

  static byte[] bytes(ByteBuffer b) {
    ByteBuffer d = b.duplicate();
    byte[] out = new byte[d.remaining()];
    d.get(out);
    return out;
  }

  static void constant(PrintStream out, String name, String doc, byte[] data) {
    StringBuilder hex = new StringBuilder();
    for (byte x : data) {
      hex.append(String.format("%02x", x & 0xFF));
    }
    int chunks = (hex.length() + 99) / 100;
    out.println("/// " + doc + " (" + data.length + " bytes).");
    out.println("const " + name + ": [StringView; " + chunks + "] = [");
    for (int i = 0; i < hex.length(); i += 100) {
      out.println("    \"" + hex.substring(i, Math.min(hex.length(), i + 100)) + "\",");
    }
    out.println("];");
  }

  static void positions(PrintStream out, String name, long[] ps) {
    StringBuilder s = new StringBuilder();
    for (int i = 0; i < ps.length; i++) {
      s.append(i == 0 ? "" : ", ").append(ps[i]);
    }
    out.println("const " + name + ": [i64; " + ps.length + "] = [" + s + "];");
  }

  public static void main(String[] args) throws Exception {
    File puffinFile = File.createTempFile("dvfixture", ".puffin");
    puffinFile.delete();
    String a = "s3://bucket/data/a.parquet";
    String b = "s3://bucket/data/b.parquet";
    long[] bPositions = {1, 2, 40000};
    List<Integer> fields = List.of(MetadataColumns.ROW_POSITION.fieldId());
    long aOffset;
    long aLength;
    long bOffset;
    long bLength;
    try (PuffinWriter w =
        Puffin.write(org.apache.iceberg.Files.localOutput(puffinFile)).createdBy("tools/dv_java_fixture").build()) {
      w.write(new Blob("deletion-vector-v1", fields, -1, -1, blob(SCATTERED), null,
          Map.of("referenced-data-file", a, "cardinality", String.valueOf(SCATTERED.length))));
      w.write(new Blob("deletion-vector-v1", fields, -1, -1, blob(bPositions), null,
          Map.of("referenced-data-file", b, "cardinality", String.valueOf(bPositions.length))));
      w.finish();
      List<BlobMetadata> written = w.writtenBlobsMetadata();
      aOffset = written.get(0).offset();
      aLength = written.get(0).length();
      bOffset = written.get(1).offset();
      bLength = written.get(1).length();
    }
    byte[] puffin = Files.readAllBytes(puffinFile.toPath());
    puffinFile.delete();
    try (PrintStream out = new PrintStream(args[0], "UTF-8")) {
      out.println("// Iceberg v3 deletion vectors as Iceberg Java 1.10 writes them (ADR-0165 §1), for the writer's tests.");
      out.println("// Made by tools/dv_java_fixture.sh; do not edit.");
      out.println();
      out.println("/// `_pos`'s field id, as Java's deletion vectors name it.");
      out.println("const DV_JAVA_FIELD: i64 = " + MetadataColumns.ROW_POSITION.fieldId() + ";");
      out.println();
      positions(out, "DV_JAVA_SCATTERED_POSITIONS", SCATTERED);
      constant(out, "DV_JAVA_SCATTERED", "The scattered positions' blob: arrays only", bytes(blob(SCATTERED)));
      out.println();
      constant(out, "DV_JAVA_DENSE", "5000 even positions from 0: one bitmap container", bytes(blob(dense())));
      out.println();
      constant(out, "DV_JAVA_RANGED", "Positions 100 to 20099: one run container", bytes(blob(ranged())));
      out.println();
      positions(out, "DV_JAVA_PUFFIN_B_POSITIONS", bPositions);
      constant(out, "DV_JAVA_PUFFIN", "A Puffin file of a's scattered positions and b's", puffin);
      out.println("const DV_JAVA_PUFFIN_A_OFFSET: u64 = " + aOffset + ";");
      out.println("const DV_JAVA_PUFFIN_A_LENGTH: u64 = " + aLength + ";");
      out.println("const DV_JAVA_PUFFIN_B_OFFSET: u64 = " + bOffset + ";");
      out.println("const DV_JAVA_PUFFIN_B_LENGTH: u64 = " + bLength + ";");
    }
  }
}
