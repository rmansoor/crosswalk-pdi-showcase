import org.pentaho.di.license.ActivationRequest;
import org.pentaho.di.license.EntitlementGrant;
import org.pentaho.di.license.EntitlementId;
import org.pentaho.di.license.InstanceLimit;
import org.pentaho.di.license.LicensePayload;
import org.pentaho.di.license.LicenseVerifier;
import org.pentaho.di.license.issuer.EntitlementIssuer;
import org.pentaho.di.license.issuer.Issuer;
import org.pentaho.di.license.issuer.Ledger;

import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.security.PrivateKey;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;

/**
 * Test-only (CWDI-167): issues activations bound to this machine with the licensing runtime's DEVELOPMENT key, one
 * folder per license state, for the seven Crosswalk plugins. Only a PDI whose runtime trusts that key accepts them.
 *
 *   IssueTestLicenses <dev-private-key.der> <outDir>
 *
 * States: core-only, other-plugin, expired (all seven ended yesterday), valid (all seven, a year), expiring (all
 * seven, ending in 10 days: runs must warn but work).
 */
public class IssueTestLicenses {
  static final long DAY = 86_400_000L;
  static final String[] PLUGINS = { "plugin.duckdb-parquet", "plugin.data-masking", "plugin.data-profiling",
    "plugin.data-quality", "plugin.secrets-manager", "plugin.rest-api", "plugin.cdc" };

  public static void main( String[] args ) throws Exception {
    PrivateKey key = Issuer.privateKey( Paths.get( args[ 0 ] ) );
    Path out = Paths.get( args[ 1 ] );
    byte[] der;
    try ( InputStream in = LicenseVerifier.class.getResourceAsStream(
      "/org/pentaho/di/license/helix-license-public-key.der" ) ) {
      der = in.readAllBytes();
    }
    LicenseVerifier verifier = new LicenseVerifier( LicenseVerifier.publicKey( der ) );
    Ledger ledger = new Ledger( out.resolve( "ledger" ) );
    EntitlementIssuer entitlements = new EntitlementIssuer( key, verifier, ledger );
    Issuer issuer = new Issuer( key, verifier, ledger );

    long now = System.currentTimeMillis();
    issue( entitlements, issuer, out, "core-only", now, List.of() );
    issue( entitlements, issuer, out, "other-plugin", now,
      List.of( new EntitlementGrant( EntitlementId.of( "plugin.other" ), now - DAY, now + 365 * DAY ) ) );
    issue( entitlements, issuer, out, "expired", now, all( now - 60 * DAY, now - DAY ) );
    issue( entitlements, issuer, out, "valid", now, all( now - DAY, now + 365 * DAY ) );
    issue( entitlements, issuer, out, "expiring", now, all( now - DAY, now + 10 * DAY ) );
  }

  static List<EntitlementGrant> all( long from, long to ) {
    List<EntitlementGrant> grants = new ArrayList<>();
    for ( String id : PLUGINS ) {
      grants.add( new EntitlementGrant( EntitlementId.of( id ), from, to ) );
    }
    return grants;
  }

  static void issue( EntitlementIssuer entitlements, Issuer issuer, Path out, String name, long now,
                     List<EntitlementGrant> plugins ) throws Exception {
    List<EntitlementGrant> grants = new ArrayList<>();
    grants.add( new EntitlementGrant( EntitlementId.CORE, now - 60 * DAY, now + 365 * DAY ) );
    grants.addAll( plugins );
    LicensePayload payload = LicensePayload.withEntitlements( UUID.randomUUID(), "crosswalk-license-matrix-" + name,
      "ce", now - 60 * DAY, now + 365 * DAY, InstanceLimit.NONE, false, UUID.randomUUID(), 1, grants );
    Issuer.Renewed issued = entitlements.issue( UUID.randomUUID(), payload );
    Issuer.Activated activated = issuer.activate( ActivationRequest.forThisMachine( issued.key ) );
    Path dir = Files.createDirectories( out.resolve( name ) );
    Files.writeString( dir.resolve( "license" ), activated.code, StandardCharsets.UTF_8 );
    System.out.println( name + ": " + grants.size() + " grants" );
  }
}
