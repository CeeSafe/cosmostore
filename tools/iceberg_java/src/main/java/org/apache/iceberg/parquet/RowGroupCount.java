package org.apache.iceberg.parquet;

import org.apache.iceberg.encryption.NativeEncryptionInputFile;
import org.apache.iceberg.io.InputFile;
import org.apache.iceberg.util.ByteBuffers;
import org.apache.parquet.ParquetReadOptions;
import org.apache.parquet.crypto.FileDecryptionProperties;
import org.apache.parquet.hadoop.ParquetFileReader;

/**
 * How many row groups an encrypted Parquet file has, by parquet-java's own reader (cosmostore ADR-0169, the M52 exit
 * review's I1): so that the check knows a merged file of several row groups was read, each of whose AADs names its
 * group's stored ordinal. In Iceberg's package for {@code ParquetIO}, which is not public.
 */
public final class RowGroupCount {
    private RowGroupCount() {}

    public static int of(InputFile file) throws Exception {
        NativeEncryptionInputFile encrypted = (NativeEncryptionInputFile) file;
        FileDecryptionProperties decryption = FileDecryptionProperties.builder()
            .withFooterKey(ByteBuffers.toByteArray(encrypted.keyMetadata().encryptionKey()))
            .withAADPrefix(ByteBuffers.toByteArray(encrypted.keyMetadata().aadPrefix()))
            .build();
        try (ParquetFileReader reader = ParquetFileReader.open(ParquetIO.file(encrypted.encryptedInputFile()),
                ParquetReadOptions.builder().withDecryption(decryption).build())) {
            return reader.getRowGroups().size();
        }
    }
}
