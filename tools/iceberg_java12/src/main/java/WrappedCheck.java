import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import org.apache.iceberg.DataFile;
import org.apache.iceberg.DeleteFile;
import org.apache.iceberg.FileScanTask;
import org.apache.iceberg.HasTableOperations;
import org.apache.iceberg.ManifestFile;
import org.apache.iceberg.PartitionSpec;
import org.apache.iceberg.Schema;
import org.apache.iceberg.Snapshot;
import org.apache.iceberg.Table;
import org.apache.iceberg.TableMetadata;
import org.apache.iceberg.WrappedTables;
import org.apache.iceberg.aws.AwsKeyManagementClient;
import org.apache.iceberg.catalog.Namespace;
import org.apache.iceberg.catalog.TableIdentifier;
import org.apache.iceberg.data.GenericRecord;
import org.apache.iceberg.data.Record;
import org.apache.iceberg.data.WrappedDeletes;
import org.apache.iceberg.data.parquet.GenericParquetWriter;
import org.apache.iceberg.encryption.EncryptedKey;
import org.apache.iceberg.encryption.EncryptedOutputFile;
import org.apache.iceberg.io.CloseableIterable;
import org.apache.iceberg.io.DataWriter;
import org.apache.iceberg.io.OutputFile;
import org.apache.iceberg.parquet.Parquet;
import org.apache.iceberg.rest.RESTCatalog;
import org.apache.iceberg.types.Types;

/**
 * Iceberg Java 1.12's engine against `cosmostore serve` (ADR-0173 slice 5): a v3 table it encrypts with KMS-wrapped
 * keys, its {@code StandardEncryptionManager} given the table's keys and Iceberg's own {@code AwsKeyManagementClient}
 * pointed at this server's KMS API, which wraps its key-encryption key under the server's KMS key {@code orders}.
 *
 * <p>{@code wrapped-create}: the table, its {@code encryption.key-id} the key's ARN. {@code wrapped-write}: three files
 * of 10 rows, each its own append, then an equality delete (ids 5 and 100007) and a deletion vector of the first
 * file's rows 2 and 4 (ADR-0177). {@code wrapped-read}: the table as it is.
 * Each prints its live files, delete files, whether each manifest and delete file has a key, the table's key-encryption
 * keys and keys, its current snapshot's key, and each row read as Spark reads it with its row id.
 *
 * <p>usage: java WrappedCheck ENDPOINT WAREHOUSE_ARN wrapped-create|wrapped-write|wrapped-read
 */
public class WrappedCheck {
    static final Schema SCHEMA = new Schema(
        Types.NestedField.required(1, "id", Types.LongType.get()),
        Types.NestedField.optional(2, "data", Types.StringType.get()));
    static final String TABLE_KEY = "arn:aws:kms:us-east-1:000000000000:key/orders";

    static RESTCatalog catalog(String endpoint, String warehouse) {
        Map<String, String> p = new HashMap<>();
        p.put("uri", endpoint + "/iceberg");
        p.put("warehouse", warehouse);
        p.put("rest.sigv4-enabled", "true");
        p.put("rest.signing-name", "s3tables");
        p.put("rest.signing-region", "us-east-1");
        p.put("io-impl", "org.apache.iceberg.aws.s3.S3FileIO");
        p.put("s3.endpoint", endpoint);
        p.put("s3.path-style-access", "true");
        p.put("client.region", "us-east-1");
        p.put("s3.access-key-id", System.getenv("AWS_ACCESS_KEY_ID"));
        p.put("s3.secret-access-key", System.getenv("AWS_SECRET_ACCESS_KEY"));
        p.put("rest.access-key-id", System.getenv("AWS_ACCESS_KEY_ID"));
        p.put("rest.secret-access-key", System.getenv("AWS_SECRET_ACCESS_KEY"));
        RESTCatalog c = new RESTCatalog();
        c.initialize("cosmo", p);
        return c;
    }

    /** Iceberg's own KMS client, pointed at this server's KMS API. */
    static AwsKeyManagementClient kms(String endpoint) {
        Map<String, String> p = new HashMap<>();
        p.put("kms.endpoint", endpoint);
        p.put("client.region", "us-east-1");
        AwsKeyManagementClient k = new AwsKeyManagementClient();
        k.initialize(p);
        return k;
    }

    static DataFile writeFile(Table table, long first, int rows) throws Exception {
        OutputFile plain = WrappedTables.plainIo(table).newOutputFile(
            table.locationProvider().newDataLocation(UUID.randomUUID() + ".parquet"));
        EncryptedOutputFile out = table.encryption().encrypt(plain);
        DataWriter<Record> w = Parquet.writeData(out)
            .schema(SCHEMA)
            .createWriterFunc(GenericParquetWriter::create)
            .overwrite()
            .withSpec(PartitionSpec.unpartitioned())
            .withKeyMetadata(out.keyMetadata())
            .build();
        try (w) {
            for (int i = 0; i < rows; i++) {
                GenericRecord r = GenericRecord.create(SCHEMA);
                r.setField("id", first + i);
                r.setField("data", "row " + (first + i));
                w.write(r);
            }
        }
        return w.toDataFile();
    }

    static void print(Table table) throws Exception {
        TableMetadata m = ((HasTableOperations) table).operations().current();
        int files = 0;
        Set<String> deletes = new HashSet<>();
        boolean deletesKeyed = true;
        for (FileScanTask t : table.newScan().planFiles()) {
            files++;
            for (DeleteFile d : t.deletes()) {
                if (deletes.add(d.location()) && d.keyMetadata() == null) deletesKeyed = false;
            }
        }
        System.out.println("files " + files);
        System.out.println("delete-files " + deletes.size());
        System.out.println("deletes-keyed " + (deletes.isEmpty() ? "none" : Boolean.toString(deletesKeyed)));
        boolean keyed = true;
        int manifests = 0;
        Snapshot s = m.currentSnapshot();
        for (ManifestFile f : s.allManifests(table.io())) {
            manifests++;
            if (f.keyMetadata() == null) keyed = false;
        }
        System.out.println("manifests-keyed " + (manifests > 0 && keyed));
        List<String> keks = new ArrayList<>();
        for (EncryptedKey k : m.encryptionKeys()) {
            if (TABLE_KEY.equals(k.encryptedById())) keks.add(k.keyId());
        }
        System.out.println("keks " + String.join(",", keks));
        System.out.println("keys " + m.encryptionKeys().size());
        boolean named = false;
        for (EncryptedKey k : m.encryptionKeys()) {
            if (k.keyId().equals(s.keyId())) named = true;
        }
        System.out.println("snapshot-key-named " + (s.keyId() != null && named));
        System.out.println("manifest-list " + s.manifestListLocation());
        System.out.println("operation " + s.operation());
        System.out.println("format " + m.formatVersion());
        for (long[] r : WrappedDeletes.rows(table, true)) {
            System.out.println("id " + r[0]);
            System.out.println("row " + r[0] + " " + r[1]);
        }
    }

    public static void main(String[] args) throws Exception {
        RESTCatalog c = catalog(args[0], args[1]);
        TableIdentifier name = TableIdentifier.of(Namespace.of("javans"), "wrapped");
        if (args[2].equals("wrapped-create")) {
            if (!c.namespaceExists(Namespace.of("javans"))) c.createNamespace(Namespace.of("javans"));
            Table table = c.buildTable(name, SCHEMA)
                .withProperty("format-version", "3")
                .withProperty("encryption.key-id", TABLE_KEY)
                .create();
            System.out.println("format " + ((HasTableOperations) table).operations().current().formatVersion());
            return;
        }
        Table table = WrappedTables.of(c.loadTable(name), kms(args[0]));
        if (args[2].equals("wrapped-write")) {
            DataFile first = null;
            for (int f = 0; f < 3; f++) {
                DataFile d = writeFile(table, f * 100000L, 10);
                if (first == null) first = d;
                table.newAppend().appendFile(d).commit();
            }
            table.newRowDelta().addDeletes(WrappedDeletes.ids(table, 5, 100007)).commit();
            // Rows 2 and 4 of the first file, as a deletion vector its engine writes with its key (ADR-0177).
            table.newRowDelta().addDeletes(WrappedDeletes.vector(table, first, 2, 4)).commit();
            table.refresh();
        }
        print(table);
    }
}
