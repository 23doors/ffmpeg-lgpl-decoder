import java.io.File;

/** Runs tlsread where Android's own certificate check is: in a Java VM (app_process). */
public class TlsRead {
    static native int run(String[] args);

    public static void main(String[] args) throws Exception {
        String home = System.getenv("TLSREAD_HOME");
        System.load(home + "/libtlsread.so");
        if (new File(home, "cacerts-added").isDirectory()) {
            // Where this process looks for the user's authorities: ours, the device's own list stays as it is.
            Class.forName("com.android.org.conscrypt.TrustedCertificateStore")
                    .getMethod("setDefaultUserDirectory", File.class)
                    .invoke(null, new File(home));
        }
        System.exit(run(args));
    }
}
