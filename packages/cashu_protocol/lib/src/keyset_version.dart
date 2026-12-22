/// Whether [keysetId], short or full, is one of a v3 keyset, which signs with
/// BLS12-381 (NUT-02).
bool isV3KeysetId(String keysetId) => keysetId.startsWith('02');
