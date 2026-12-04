package org.apache.iceberg.encryption;

import java.io.File;
import java.io.PrintStream;
import java.nio.ByteBuffer;
import java.nio.file.Files;
import org.apache.iceberg.PartitionSpec;
import org.apache.iceberg.Schema;
import org.apache.iceberg.data.GenericRecord;
import org.apache.iceberg.data.Record;
import org.apache.iceberg.data.parquet.GenericParquetWriter;
import org.apache.iceberg.io.DataWriter;
import org.apache.iceberg.io.OutputFile;
import org.apache.iceberg.io.PositionOutputStream;
import org.apache.iceberg.parquet.Parquet;
import org.apache.iceberg.types.Types;
import org.apache.parquet.column.ParquetProperties;
import org.apache.parquet.crypto.FileEncryptionProperties;
import org.apache.parquet.example.data.Group;
import org.apache.parquet.example.data.simple.SimpleGroupFactory;
import org.apache.parquet.hadoop.ParquetWriter;
import org.apache.parquet.hadoop.example.ExampleParquetWriter;
import org.apache.parquet.io.LocalOutputFile;
import org.apache.parquet.schema.MessageType;
import org.apache.parquet.schema.MessageTypeParser;

/**
 * Writes src/s3/enc_java_fixtures.cee (cosmostore ADR-0169, slice 1): Iceberg Java 1.10's own encryption, as its
 * {@code StandardEncryptionManager} writes it, for cosmostore's readers and writers to be checked against:
 * <ul>
 *   <li>a {@code StandardKeyMetadata} (version byte, then Avro: the key, the AAD prefix);
 *   <li>AES-GCM streams ({@code AGS1}), as manifests are written, under 16- and 32-byte keys;
 *   <li>Parquet files of five rows under Parquet's modular encryption (AES_GCM_V1, the AAD prefix not stored), as
 *       data files are written, under both keys;
 *   <li>a Parquet file of v2 pages, with a dictionary, nulls, three row groups and several pages each, under the
 *       32-byte key, by parquet-java's own writer.
 * </ul>
 * In this package for {@code StandardKeyMetadata} and {@code AesGcmOutputFile}, which are not public.
 *
 * <p>usage: see tools/enc_java_fixture.sh
 */
public class EncJavaFixture {
  static final Schema SCHEMA = new Schema(
      Types.NestedField.required(1, "id", Types.LongType.get()),
      Types.NestedField.optional(2, "data", Types.StringType.get()));

  static byte[] counting(int n, int from) {
    byte[] out = new byte[n];
    for (int i = 0; i < n; i++) out[i] = (byte) (from + i);
    return out;
  }

  static final byte[] KEY16 = counting(16, 0);
  static final byte[] KEY32 = counting(32, 0);
  static final byte[] AAD = counting(16, 0xA0);
  static final byte[] PLAIN = "Iceberg manifests are AES-GCM streams of 1 MiB blocks.".getBytes();

  static OutputFile local(File f) {
    return org.apache.iceberg.Files.localOutput(f);
  }

  static byte[] stream(byte[] key, byte[] plain) throws Exception {
    File f = File.createTempFile("encfixture", ".ags1");
    f.delete();
    OutputFile out = new AesGcmOutputFile(local(f), key, AAD);
    try (PositionOutputStream s = out.create()) {
      s.write(plain);
    }
    byte[] bytes = Files.readAllBytes(f.toPath());
    f.delete();
    return bytes;
  }

  static byte[] parquet(byte[] key) throws Exception {
    File f = File.createTempFile("encfixture", ".parquet");
    f.delete();
    DataWriter<Record> w = Parquet.writeData(local(f))
        .schema(SCHEMA)
        .createWriterFunc(GenericParquetWriter::create)
        .withSpec(PartitionSpec.unpartitioned())
        .withFileEncryptionKey(ByteBuffer.wrap(key))
        .withAADPrefix(ByteBuffer.wrap(AAD))
        .build();
    try (w) {
      for (int i = 0; i < 5; i++) {
        GenericRecord r = GenericRecord.create(SCHEMA);
        r.setField("id", 100L + i);
        r.setField("data", "row " + i);
        w.write(r);
      }
    }
    byte[] bytes = Files.readAllBytes(f.toPath());
    f.delete();
    return bytes;
  }

  /**
   * Thirty rows, ids 200 to 229, data "v" and the id mod 3, null where the id is a multiple of 7: v2 pages of at most
   * 4 rows, row groups of 10, a dictionary. Written by parquet-java's own writer, whose page checks Iceberg's builder
   * does not reach, with the encryption Iceberg asks of it (the key, the AAD prefix not stored).
   */
  static byte[] parquetV2(byte[] key) throws Exception {
    File f = File.createTempFile("encfixture", ".parquet");
    f.delete();
    MessageType schema = MessageTypeParser.parseMessageType(
        "message table { required int64 id = 1; optional binary data (STRING) = 2; }");
    FileEncryptionProperties encryption =
        FileEncryptionProperties.builder(key).withAADPrefix(AAD).withoutAADPrefixStorage().build();
    try (ParquetWriter<Group> w = ExampleParquetWriter.builder(new LocalOutputFile(f.toPath()))
        .withType(schema)
        .withEncryption(encryption)
        .withWriterVersion(ParquetProperties.WriterVersion.PARQUET_2_0)
        .withDictionaryEncoding(true)
        .withPageRowCountLimit(4)
        .withMinRowCountForPageSizeCheck(1)
        .withRowGroupRowCountLimit(10)
        .build()) {
      SimpleGroupFactory rows = new SimpleGroupFactory(schema);
      for (int i = 0; i < 30; i++) {
        Group r = rows.newGroup().append("id", 200L + i);
        if ((200 + i) % 7 != 0) r.append("data", "v" + ((200 + i) % 3));
        w.write(r);
      }
    }
    byte[] bytes = Files.readAllBytes(f.toPath());
    f.delete();
    return bytes;
  }

  static void constant(PrintStream out, String name, String doc, byte[] data) {
    StringBuilder hex = new StringBuilder();
    for (byte x : data) hex.append(String.format("%02x", x & 0xFF));
    int chunks = Math.max(1, (hex.length() + 99) / 100);
    out.println("/// " + doc + " (" + data.length + " bytes).");
    out.println("const " + name + ": [StringView; " + chunks + "] = [");
    if (hex.length() == 0) out.println("    \"\",");
    for (int i = 0; i < hex.length(); i += 100) {
      out.println("    \"" + hex.substring(i, Math.min(hex.length(), i + 100)) + "\",");
    }
    out.println("];");
  }

  public static void main(String[] args) throws Exception {
    try (PrintStream out = new PrintStream(args[0], "UTF-8")) {
      out.println("// Iceberg Java 1.10's own encryption (ADR-0169), for cosmostore's readers and writers to be checked against.");
      out.println("// Made by tools/enc_java_fixture.sh; do not edit. Keys are bytes 0, 1, 2, …; the AAD prefix bytes 0xA0 on.");
      out.println();
      constant(out, "ENC_JAVA_KEY_METADATA16", "StandardKeyMetadata of the 16-byte key and the AAD prefix",
          ByteBuffers(new StandardKeyMetadata(KEY16, AAD).buffer()));
      constant(out, "ENC_JAVA_KEY_METADATA32", "StandardKeyMetadata of the 32-byte key and the AAD prefix",
          ByteBuffers(new StandardKeyMetadata(KEY32, AAD).buffer()));
      out.println();
      constant(out, "ENC_JAVA_PLAIN", "The streams' plaintext", PLAIN);
      constant(out, "ENC_JAVA_STREAM16", "PLAIN as an AGS1 stream under the 16-byte key", stream(KEY16, PLAIN));
      constant(out, "ENC_JAVA_STREAM32", "PLAIN as an AGS1 stream under the 32-byte key", stream(KEY32, PLAIN));
      constant(out, "ENC_JAVA_STREAM32_EMPTY", "An empty AGS1 stream under the 32-byte key", stream(KEY32, new byte[0]));
      out.println();
      constant(out, "ENC_JAVA_PARQUET16",
          "Five rows (id 100 to 104, data \"row 0\" to \"row 4\"), Parquet AES_GCM_V1 under the 16-byte key", parquet(KEY16));
      constant(out, "ENC_JAVA_PARQUET32", "The same five rows under the 32-byte key", parquet(KEY32));
      constant(out, "ENC_JAVA_PARQUET32_V2",
          "Thirty rows (id 200 to 229, data v0 to v2 or null) in v2 pages, a dictionary, three row groups, under the"
              + " 32-byte key", parquetV2(KEY32));
    }
  }

  static byte[] ByteBuffers(ByteBuffer b) {
    ByteBuffer d = b.duplicate();
    byte[] out = new byte[d.remaining()];
    d.get(out);
    return out;
  }
}
