package org.apache.iceberg.data;

import java.io.PrintStream;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import org.apache.iceberg.DataFile;
import org.apache.iceberg.DeleteFile;
import org.apache.iceberg.EngineEncryptedTables;
import org.apache.iceberg.FileFormat;
import org.apache.iceberg.PartitionSpec;
import org.apache.iceberg.RowDelta;
import org.apache.iceberg.Schema;
import org.apache.iceberg.Table;
import org.apache.iceberg.catalog.Namespace;
import org.apache.iceberg.catalog.TableIdentifier;
import org.apache.iceberg.deletes.BaseDVFileWriter;
import org.apache.iceberg.deletes.EqualityDeleteWriter;
import org.apache.iceberg.deletes.PositionDelete;
import org.apache.iceberg.deletes.PositionDeleteWriter;
import org.apache.iceberg.inmemory.InMemoryCatalog;
import org.apache.iceberg.io.CloseableIterable;
import org.apache.iceberg.io.DataWriter;
import org.apache.iceberg.io.InputFile;
import org.apache.iceberg.io.OutputFileFactory;
import org.apache.iceberg.io.SeekableInputStream;
import org.apache.iceberg.types.Types;

/**
 * Writes src/s3/enc_java_delete_fixtures.cee (cosmostore ADR-0171, slice 1): the delete files Iceberg Java 1.10's
 * engine writes in a table it encrypts ({@code StandardEncryptionManager}, {@code EncryptingFileIO}), through its own
 * writer factories as an engine calls them:
 * <ul>
 *   <li>v2: a data file of ten rows, a position delete file (rows 1 and 3) and an equality delete file (ids 105, 107);
 *   <li>v3: the same data file and a deletion vector (rows 2 and 4).
 * </ul>
 * Each file's bytes are written out with its entry's {@code key_metadata}, and the findings to standard error: what
 * each delete file's entry holds, how its bytes begin, and whether Java reads the table back. In this package for
 * {@code GenericFileWriterFactory}, which is not public.
 *
 * <p>usage: see tools/enc_java_fixture.sh
 */
public class EncDeleteProbe {
  static final Schema SCHEMA = new Schema(
      Types.NestedField.required(1, "id", Types.LongType.get()),
      Types.NestedField.optional(2, "data", Types.StringType.get()));

  static final List<String> FINDINGS = new ArrayList<>();

  static void finding(String s) {
    FINDINGS.add(s);
    System.err.println(s);
  }

  static Table table(InMemoryCatalog catalog, String name, int version) {
    Table raw = catalog.createTable(TableIdentifier.of("probe", name), SCHEMA, PartitionSpec.unpartitioned(),
        Map.of("format-version", Integer.toString(version)));
    return EngineEncryptedTables.of(raw, 16);
  }

  static byte[] raw(Table plain, String path) throws Exception {
    InputFile in = plain.io().newInputFile(path);
    byte[] out = new byte[(int) in.getLength()];
    try (SeekableInputStream s = in.newStream()) {
      int at = 0;
      while (at < out.length) {
        int n = s.read(out, at, out.length - at);
        if (n < 0) break;
        at += n;
      }
    }
    return out;
  }

  static byte[] bytesOf(ByteBuffer b) {
    if (b == null) return null;
    ByteBuffer d = b.duplicate();
    byte[] out = new byte[d.remaining()];
    d.get(out);
    return out;
  }

  static String magic(byte[] b) {
    return b.length < 4 ? "(short)" : new String(b, 0, 4, java.nio.charset.StandardCharsets.ISO_8859_1);
  }

  static DataFile data(Table t, OutputFileFactory files) throws Exception {
    GenericFileWriterFactory writers = GenericFileWriterFactory.builderFor(t).dataFileFormat(FileFormat.PARQUET).build();
    DataWriter<Record> w = writers.newDataWriter(files.newOutputFile(), t.spec(), null);
    try (w) {
      for (int i = 0; i < 10; i++) {
        GenericRecord r = GenericRecord.create(SCHEMA);
        r.setField("id", 100L + i);
        r.setField("data", "row " + i);
        w.write(r);
      }
    }
    return w.toDataFile();
  }

  static long count(Table t, String name) {
    try (CloseableIterable<Record> rows = IcebergGenerics.read(t).build()) {
      long n = 0;
      StringBuilder ids = new StringBuilder();
      for (Record r : rows) {
        n++;
        ids.append(' ').append(r.getField("id"));
      }
      finding(name + ": Java reads " + n + " rows:" + ids);
      return n;
    } catch (Exception e) {
      finding(name + ": Java does not read the table: " + e.getClass().getSimpleName() + ": " + e.getMessage());
      for (StackTraceElement f : e.getStackTrace()) {
        if (f.getClassName().startsWith("org.apache.iceberg")) System.err.println("    at " + f);
      }
      return -1;
    }
  }

  /** Opens a delete file with its key, as Spark's readers do; Iceberg's generic one opens it by its path alone. */
  static final class KeyedDeleteFilter extends GenericDeleteFilter {
    private final org.apache.iceberg.io.FileIO io;

    KeyedDeleteFilter(org.apache.iceberg.io.FileIO io, org.apache.iceberg.FileScanTask task, Schema schema) {
      super(io, task, schema, schema);
      this.io = io;
    }

    @Override
    protected InputFile loadInputFile(DeleteFile deleteFile) {
      return io.newInputFile(deleteFile);
    }
  }

  /** The table's rows read as Spark reads them: each data file and each delete file opened with its key. */
  static long countKeyed(Table t, String name) {
    long n = 0;
    StringBuilder ids = new StringBuilder();
    try (CloseableIterable<org.apache.iceberg.FileScanTask> tasks = t.newScan().planFiles()) {
      for (org.apache.iceberg.FileScanTask task : tasks) {
        KeyedDeleteFilter filter = new KeyedDeleteFilter(t.io(), task, t.schema());
        Schema read = filter.requiredSchema();
        CloseableIterable<Record> rows = org.apache.iceberg.parquet.Parquet.read(t.io().newInputFile(task.file()))
            .project(read)
            .createReaderFunc(fs -> org.apache.iceberg.data.parquet.GenericParquetReaders.buildReader(read, fs))
            .build();
        try (CloseableIterable<Record> kept = filter.filter(rows)) {
          for (Record r : kept) {
            n++;
            ids.append(' ').append(r.getField("id"));
          }
        }
      }
      finding(name + ", each file opened with its key: Java reads " + n + " rows:" + ids);
      return n;
    } catch (Exception e) {
      finding(name + ", each file opened with its key: Java does not read the table: "
          + e.getClass().getSimpleName() + ": " + e.getMessage());
      return -1;
    }
  }

  static void describe(Table plain, String name, DeleteFile d) throws Exception {
    byte[] bytes = raw(plain, d.location());
    finding(name + ": " + d.format() + " " + d.content() + ", key_metadata "
        + (d.keyMetadata() == null ? "none" : bytesOf(d.keyMetadata()).length + " bytes")
        + ", file_size_in_bytes " + d.fileSizeInBytes() + ", stored " + bytes.length + ", begins " + magic(bytes)
        + (d.contentOffset() == null ? "" : ", blob at " + d.contentOffset() + " of " + d.contentSizeInBytes()));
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
    InMemoryCatalog catalog = new InMemoryCatalog();
    catalog.initialize("probe", Map.of());
    catalog.createNamespace(Namespace.of("probe"));

    // v2: position and equality deletes, Parquet.
    Table v2 = table(catalog, "v2", 2);
    Table v2plain = catalog.loadTable(TableIdentifier.of("probe", "v2"));
    OutputFileFactory files2 = OutputFileFactory.builderFor(v2, 1, 1).format(FileFormat.PARQUET).build();
    DataFile data2 = data(v2, files2);
    GenericFileWriterFactory deletes = GenericFileWriterFactory.builderFor(v2)
        .dataFileFormat(FileFormat.PARQUET)
        .deleteFileFormat(FileFormat.PARQUET)
        .equalityFieldIds(new int[] {1})
        .equalityDeleteRowSchema(SCHEMA.select("id"))
        .build();
    PositionDeleteWriter<Record> pw = deletes.newPositionDeleteWriter(files2.newOutputFile(), v2.spec(), null);
    try (pw) {
      for (long pos : new long[] {1, 3}) {
        PositionDelete<Record> p = PositionDelete.create();
        pw.write(p.set(data2.location(), pos, null));
      }
    }
    DeleteFile pos2 = pw.toDeleteFile();
    EqualityDeleteWriter<Record> ew = deletes.newEqualityDeleteWriter(files2.newOutputFile(), v2.spec(), null);
    Schema idOnly = SCHEMA.select("id");
    try (ew) {
      for (long id : new long[] {105, 107}) {
        GenericRecord r = GenericRecord.create(idOnly);
        r.setField("id", id);
        ew.write(r);
      }
    }
    DeleteFile eq2 = ew.toDeleteFile();
    v2.newAppend().appendFile(data2).commit();
    count(v2, "v2 before its deletes");
    v2.newRowDelta().addDeletes(pos2).addDeletes(eq2).commit();
    describe(v2plain, "v2 position delete", pos2);
    describe(v2plain, "v2 equality delete", eq2);
    count(v2, "v2");
    countKeyed(v2, "v2");

    // v3: a deletion vector.
    Table v3 = table(catalog, "v3", 3);
    Table v3plain = catalog.loadTable(TableIdentifier.of("probe", "v3"));
    OutputFileFactory files3 = OutputFileFactory.builderFor(v3, 1, 1).format(FileFormat.PARQUET).build();
    DataFile data3 = data(v3, files3);
    v3.newAppend().appendFile(data3).commit();
    count(v3, "v3 before its deletion vector");
    OutputFileFactory puffins = OutputFileFactory.builderFor(v3, 1, 2).format(FileFormat.PUFFIN).build();
    BaseDVFileWriter dvw = new BaseDVFileWriter(puffins, path -> null);
    try (dvw) {
      for (long pos : new long[] {2, 4}) dvw.delete(data3.location(), pos, v3.spec(), null);
    }
    DeleteFile dv = dvw.result().deleteFiles().get(0);
    RowDelta delta = v3.newRowDelta().addDeletes(dv);
    delta.commit();
    describe(v3plain, "v3 deletion vector", dv);
    count(v3, "v3");
    countKeyed(v3, "v3");

    try (PrintStream out = new PrintStream(args[0], "UTF-8")) {
      out.println("// Delete files Iceberg Java 1.10's engine writes in a table it encrypts (ADR-0171 slice 1), with each");
      out.println("// file's key_metadata. Made by tools/enc_java_fixture.sh; do not edit. Its findings:");
      for (String f : FINDINGS) out.println("//   " + f);
      out.println();
      constant(out, "ENC_JAVA_DEL_DATA_PATH", "The data file the v2 deletes name, its path as text",
          data2.location().getBytes(java.nio.charset.StandardCharsets.UTF_8));
      constant(out, "ENC_JAVA_DEL_DATA", "Its ten rows (id 100 to 109, data \"row 0\" to \"row 9\"), encrypted",
          raw(v2plain, data2.location()));
      constant(out, "ENC_JAVA_DEL_DATA_KEY", "Its key_metadata", bytesOf(data2.keyMetadata()));
      constant(out, "ENC_JAVA_POSITION_DELETE", "Its position deletes (rows 1 and 3), encrypted",
          raw(v2plain, pos2.location()));
      constant(out, "ENC_JAVA_POSITION_DELETE_KEY", "Their key_metadata", bytesOf(pos2.keyMetadata()));
      constant(out, "ENC_JAVA_EQUALITY_DELETE", "Its equality deletes (ids 105 and 107), encrypted",
          raw(v2plain, eq2.location()));
      constant(out, "ENC_JAVA_EQUALITY_DELETE_KEY", "Their key_metadata", bytesOf(eq2.keyMetadata()));
      constant(out, "ENC_JAVA_DV", "A deletion vector (rows 2 and 4) of the v3 table, as Java writes it",
          raw(v3plain, dv.location()));
    }
    catalog.close();
  }
}
