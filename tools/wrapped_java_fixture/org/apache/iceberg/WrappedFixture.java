package org.apache.iceberg;

import java.io.PrintStream;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Map;
import java.util.UUID;
import org.apache.iceberg.catalog.Namespace;
import org.apache.iceberg.catalog.TableIdentifier;
import org.apache.iceberg.data.GenericRecord;
import org.apache.iceberg.data.Record;
import org.apache.iceberg.DataFile;
import org.apache.iceberg.DeleteFile;
import org.apache.iceberg.FileFormat;
import org.apache.iceberg.data.parquet.GenericParquetWriter;
import org.apache.iceberg.deletes.BaseDVFileWriter;
import org.apache.iceberg.io.OutputFileFactory;
import org.apache.iceberg.encryption.EncryptedKey;
import org.apache.iceberg.encryption.EncryptedOutputFile;
import org.apache.iceberg.encryption.EncryptionUtil;
import org.apache.iceberg.encryption.KeyManagementClient;
import org.apache.iceberg.inmemory.InMemoryCatalog;
import org.apache.iceberg.io.DataWriter;
import org.apache.iceberg.io.InputFile;
import org.apache.iceberg.io.OutputFile;
import org.apache.iceberg.io.SeekableInputStream;
import org.apache.iceberg.parquet.Parquet;
import org.apache.iceberg.types.Types;

/**
 * Writes src/s3/wrapped_java_fixtures.cee (cosmostore ADR-0173, slice 1): a table Iceberg Java 1.12's engine encrypts
 * with KMS-wrapped keys (an in-memory catalog's, wrapped as {@link WrappedTables} wraps the check's), after one
 * append: its metadata, whose {@code encryption-keys} hold a key-encryption key wrapped by the KMS and the manifest
 * list's key sealed under that KEK; the KEK in the clear, as the KMS gave it; the manifest list as stored (an AES-GCM
 * stream) and as Java reads it; and the manifest list's key metadata as Java opens it.
 *
 * <p>The KMS here is the fixture's own: its wrapped form is the key after a marker, so that the KEK is known. The
 * server's own KMS (slice 2) wraps for real; what cosmostore must read as Java writes it is everything under the KEK.
 * In Iceberg's package for {@code ManifestLists} and {@code BaseManifestListFile}, which are not public.
 *
 * <p>usage: see tools/wrapped_java_fixture.sh
 */
public class WrappedFixture {
    static final Schema SCHEMA = new Schema(
        Types.NestedField.required(1, "id", Types.LongType.get()),
        Types.NestedField.optional(2, "data", Types.StringType.get()));
    static final byte[] MARK = "fixture-kms:".getBytes(StandardCharsets.UTF_8);
    static byte[] kek;

    /** Wraps a key as the marker and the key, and keeps the last one wrapped: the KEK. */
    static final class FixtureKms implements KeyManagementClient {
        @Override
        public ByteBuffer wrapKey(ByteBuffer key, String wrappingKeyId) {
            byte[] k = bytesOf(key);
            kek = k;
            byte[] out = new byte[MARK.length + k.length];
            System.arraycopy(MARK, 0, out, 0, MARK.length);
            System.arraycopy(k, 0, out, MARK.length, k.length);
            return ByteBuffer.wrap(out);
        }

        @Override
        public ByteBuffer unwrapKey(ByteBuffer wrappedKey, String wrappingKeyId) {
            byte[] w = bytesOf(wrappedKey);
            byte[] k = new byte[w.length - MARK.length];
            System.arraycopy(w, MARK.length, k, 0, k.length);
            return ByteBuffer.wrap(k);
        }

        @Override
        public void initialize(Map<String, String> properties) {}
    }

    static byte[] bytesOf(ByteBuffer b) {
        ByteBuffer d = b.duplicate();
        byte[] out = new byte[d.remaining()];
        d.get(out);
        return out;
    }

    static byte[] read(InputFile in) throws Exception {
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
        catalog.initialize("fixture", Map.of());
        catalog.createNamespace(Namespace.of("fixture"));
        Map<String, String> props = new HashMap<>();
        props.put("format-version", "3");
        props.put(TableProperties.ENCRYPTION_TABLE_KEY, "tablekey");
        Table raw = catalog.createTable(TableIdentifier.of("fixture", "t"), SCHEMA, PartitionSpec.unpartitioned(), props);
        Table table = WrappedTables.of(raw, new FixtureKms());

        // One data file of five rows, encrypted by the engine, its key in its entry.
        OutputFile plain = WrappedTables.plainIo(table).newOutputFile(
            table.locationProvider().newDataLocation(UUID.randomUUID() + ".parquet"));
        EncryptedOutputFile out = table.encryption().encrypt(plain);
        DataWriter<Record> w = Parquet.writeData(out)
            .schema(SCHEMA)
            .createWriterFunc(GenericParquetWriter::create)
            .withSpec(PartitionSpec.unpartitioned())
            .withKeyMetadata(out.keyMetadata())
            .build();
        try (w) {
            for (int i = 0; i < 5; i++) {
                GenericRecord r = GenericRecord.create(SCHEMA);
                r.setField("id", 100L + i);
                r.setField("data", "row " + i);
                w.write(r);
            }
        }
        DataFile data = w.toDataFile();
        table.newAppend().appendFile(data).commit();
        table.refresh();
        // The list and its keys as they are after the append, before the deletes (ADR-0173 slice 1).
        TableMetadata m = ((HasTableOperations) table).operations().current();
        Snapshot s = m.currentSnapshot();
        String location = s.manifestListLocation();
        byte[] stored = read(WrappedTables.plainIo(table).newInputFile(location));
        BaseManifestListFile listFile = new BaseManifestListFile(location, s.keyId());
        byte[] opened = read(ManifestLists.newInputFile(table.io(), listFile));
        byte[] keyMetadata = bytesOf(EncryptionUtil.decryptManifestListKeyMetadata(listFile, table.encryption()));
        String kekId = null;
        for (EncryptedKey k : m.encryptionKeys()) {
            if ("tablekey".equals(k.encryptedById())) kekId = k.keyId();
        }
        // A deletion vector of rows 1 and 3, as its engine writes one (ADR-0177 slice 1): its Puffin file an AES-GCM
        // stream under a key of its own, in its entry.
        OutputFileFactory puffins = OutputFileFactory.builderFor(table, 1, 1).format(FileFormat.PUFFIN).build();
        BaseDVFileWriter dvw = new BaseDVFileWriter(puffins, path -> null);
        try (dvw) {
            for (long pos : new long[] {1, 3}) dvw.delete(data.location(), pos, table.spec(), null);
        }
        DeleteFile dv = dvw.result().deleteFiles().get(0);
        table.newRowDelta().addDeletes(dv).commit();
        table.refresh();
        byte[] dvStored = read(WrappedTables.plainIo(table).newInputFile(dv.location()));
        long rowsLeft = 0;
        try (org.apache.iceberg.io.CloseableIterable<Record> rows = org.apache.iceberg.data.IcebergGenerics.read(table).build()) {
            for (Record r : rows) rowsLeft++;
        } catch (Exception e) {
            rowsLeft = -1;
        }


        try (PrintStream p = new PrintStream(args[0], "UTF-8")) {
            p.println("// A table Iceberg Java 1.12's engine encrypts with KMS-wrapped keys (ADR-0173 slice 1), after one append.");
            p.println("// Made by tools/wrapped_java_fixture.sh; do not edit. Its keys are random: each is here as Java made it.");
            p.println("// encryption-keys: " + m.encryptionKeys().size() + "; snapshot key-id: " + s.keyId()
                + "; KEK id: " + kekId);
            p.println();
            constant(p, "WRAPPED_JAVA_METADATA", "The table's metadata, as Java writes it (JSON)",
                TableMetadataParser.toJson(m).getBytes(StandardCharsets.UTF_8));
            constant(p, "WRAPPED_JAVA_KEK", "The key-encryption key in the clear, as the KMS wrapped it", kek);
            constant(p, "WRAPPED_JAVA_LIST", "The manifest list as stored", stored);
            constant(p, "WRAPPED_JAVA_LIST_PLAIN", "The manifest list as Java reads it", opened);
            constant(p, "WRAPPED_JAVA_LIST_KEY", "The manifest list's key metadata, as Java opens it", keyMetadata);
            constant(p, "WRAPPED_JAVA_LIST_PATH", "The manifest list's location",
                location.getBytes(StandardCharsets.UTF_8));
            p.println();
            p.println("// A deletion vector of the data file's rows 1 and 3 (ADR-0177 slice 1): file_size_in_bytes "
                + dv.fileSizeInBytes() + ", stored " + dvStored.length + ", blob at " + dv.contentOffset() + " of "
                + dv.contentSizeInBytes() + "; Java's generic reader then reads " + rowsLeft + " rows.");
            constant(p, "WRAPPED_JAVA_DV", "The deletion vector's Puffin file as stored", dvStored);
            constant(p, "WRAPPED_JAVA_DV_KEY", "Its entry's key_metadata", bytesOf(dv.keyMetadata()));
            constant(p, "WRAPPED_JAVA_DV_DATA_PATH", "The data file it names",
                data.location().getBytes(StandardCharsets.UTF_8));
            p.println("const WRAPPED_JAVA_DV_SIZE: u64 = " + dv.fileSizeInBytes() + ";");
            p.println("const WRAPPED_JAVA_DV_OFFSET: u64 = " + dv.contentOffset() + ";");
            p.println("const WRAPPED_JAVA_DV_LENGTH: u64 = " + dv.contentSizeInBytes() + ";");
        }
        catalog.close();
    }
}
