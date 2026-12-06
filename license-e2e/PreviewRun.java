import org.pentaho.di.core.KettleEnvironment;
import org.pentaho.di.core.row.RowMetaInterface;
import org.pentaho.di.trans.Trans;
import org.pentaho.di.trans.TransMeta;
import org.pentaho.di.trans.step.RowAdapter;
import org.pentaho.di.trans.step.StepInterface;

import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Test-only (CWDI-167): runs a transformation the way Spoon's Preview does (Trans.setPreview(true)) and reports what
 * one step sent. Run inside a PDI installation's classpath, with its plugins and HELIX_LICENSE_FILE set.
 *
 *   PreviewRun <file.ktr> <step name> [NAME=value ...]
 *
 * Prints one line: "PREVIEW rows=<n> first=<first row> errors=<n>", or "PREVIEW refused: <reason>" when a step
 * refused to start.
 */
public class PreviewRun {
  public static void main( String[] args ) throws Exception {
    KettleEnvironment.init( false );
    TransMeta transMeta = new TransMeta( args[ 0 ] );
    for ( int i = 2; i < args.length; i++ ) {
      String[] kv = args[ i ].split( "=", 2 );
      transMeta.setParameterValue( kv[ 0 ], kv[ 1 ] );
    }
    Trans trans = new Trans( transMeta );
    trans.setPreview( true );
    trans.activateParameters();
    try {
      trans.prepareExecution( null );
    } catch ( Exception refused ) {
      String why = String.valueOf( trans.getLogChannel() == null ? refused.getMessage() : refused.getMessage() );
      System.out.println( "PREVIEW refused: " + why.replaceAll( "\\s+", " " ) );
      System.exit( 3 );
    }
    StepInterface step = trans.findRunThread( args[ 1 ] );
    if ( step == null ) {
      System.out.println( "PREVIEW no such step: " + args[ 1 ] );
      System.exit( 2 );
    }
    AtomicInteger rows = new AtomicInteger();
    AtomicReference<String> first = new AtomicReference<>( "" );
    step.addRowListener( new RowAdapter() {
      @Override
      public void rowWrittenEvent( RowMetaInterface rowMeta, Object[] row ) {
        if ( rows.getAndIncrement() == 0 ) {
          StringBuilder b = new StringBuilder();
          for ( int i = 0; i < rowMeta.size(); i++ ) {
            try {
              b.append( i == 0 ? "" : "," ).append( rowMeta.getString( row, i ) );
            } catch ( Exception e ) {
              b.append( i == 0 ? "" : "," ).append( "?" );
            }
          }
          first.set( b.toString() );
        }
      }
    } );
    trans.startThreads();
    trans.waitUntilFinished();
    System.out.println( "PREVIEW rows=" + rows.get() + " first=" + first.get() + " errors=" + trans.getErrors() );
    System.exit( 0 );
  }
}
