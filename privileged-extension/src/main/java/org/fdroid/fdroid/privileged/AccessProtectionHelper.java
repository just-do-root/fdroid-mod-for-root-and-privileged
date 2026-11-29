/*
 * Copyright (C) 2016 Dominik Schürmann <dominik@dominikschuermann.de>
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package org.fdroid.fdroid.privileged;

import android.annotation.SuppressLint;
import android.content.Context;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.Signature;
import android.os.Binder;
import android.os.Build;
import android.util.Log;
import android.util.Pair;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.util.regex.Pattern;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HashSet;

public class AccessProtectionHelper {

    private static final Pattern SHA256_HEX = Pattern.compile("^[0-9a-fA-F]{64}$");

    Context context;
    PackageManager pm;
    HashSet<Pair<String, String>> whitelist;

    AccessProtectionHelper(Context context) {
        this(context, ClientWhitelist.whitelist);
    }

    AccessProtectionHelper(Context context, HashSet<Pair<String, String>> whitelist) {
        this.context = context;
        this.pm = context.getPackageManager();
        this.whitelist = whitelist;
    }

    /**
     * Checks if process that binds to this service (i.e. the package name corresponding to the
     * process) is in the whitelist. Never throws: any problem means "not allowed".
     *
     * @return true if process is allowed to use this service
     */
    public boolean isCallerAllowed() {
        try {
            return isUidAllowed(Binder.getCallingUid());
        } catch (RuntimeException e) {
            Log.e(PrivilegedService.TAG, "Access check failed, denying", e);
            return false;
        }
    }

    /**
     * @return the package name of the caller if (and only if) the caller is allowed, else null.
     */
    public String getAllowedCallerPackage() {
        try {
            String[] packages = pm.getPackagesForUid(Binder.getCallingUid());
            if (packages == null || packages.length != 1) {
                return null;
            }
            return isPackageAllowed(packages[0]) ? packages[0] : null;
        } catch (RuntimeException e) {
            Log.e(PrivilegedService.TAG, "Access check failed, denying", e);
            return null;
        }
    }

    private boolean isUidAllowed(int uid) {
        String[] callingPackages = pm.getPackagesForUid(uid);
        // Shared UIDs are refused: with more than one package behind a UID we can't know which
        // one is talking to us, so only a UID with exactly one package can be matched exactly.
        if (callingPackages == null || callingPackages.length != 1) {
            Log.e(PrivilegedService.TAG, "Caller UID has no or several packages, denying");
            return false;
        }
        return isPackageAllowed(callingPackages[0]);
    }

    public boolean isPackageAllowed(String packageName) {
        if (packageName == null) {
            return false;
        }
        byte[] packageHash;
        try {
            packageHash = MessageDigest.getInstance("SHA-256").digest(getPackageCertificate(packageName));
        } catch (NoSuchAlgorithmException | RuntimeException e) {
            Log.e(PrivilegedService.TAG, "Could not read certificate of " + packageName, e);
            return false;
        }
        for (Pair<String, String> whitelistEntry : whitelist) {
            String whitelistHashString = whitelistEntry.second;
            // entries without a valid hash (e.g. no keystore at build time) never match
            if (whitelistHashString == null || !SHA256_HEX.matcher(whitelistHashString).matches()) {
                continue;
            }
            boolean packageNameMatches = packageName.equals(whitelistEntry.first);
            // constant time compare
            boolean packageCertMatches = MessageDigest.isEqual(
                    hexStringToByteArray(whitelistHashString), packageHash);
            if (packageNameMatches && packageCertMatches) {
                return true;
            }
        }
        Log.e(PrivilegedService.TAG, "Package is NOT allowed to access the privileged extension: " + packageName);
        return false;
    }

    private byte[] getPackageCertificate(String packageName) {
        try {
            Signature[] certificates;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                // the signers the APK is really signed with now
                PackageInfo pkgInfo = pm.getPackageInfo(packageName, PackageManager.GET_SIGNING_CERTIFICATES);
                certificates = pkgInfo.signingInfo == null ? null : pkgInfo.signingInfo.getApkContentsSigners();
            } else {
                @SuppressLint({"PackageManagerGetSignatures", "WrongConstant"})
                PackageInfo pkgInfo = pm.getPackageInfo(packageName, PackageManager.GET_SIGNATURES);
                certificates = pkgInfo.signatures;
            }
            if (certificates == null || certificates.length == 0) {
                throw new IllegalStateException("No signing certificates for " + packageName);
            }
            // NOTE: Silly Android API naming: Signatures are actually certificates.
            // We hash the bytes of *all* of them (same value as before, so existing whitelist
            // entries keep working).
            ByteArrayOutputStream outputStream = new ByteArrayOutputStream();
            for (Signature cert : certificates) {
                outputStream.write(cert.toByteArray());
            }
            return outputStream.toByteArray();
        } catch (PackageManager.NameNotFoundException | IOException e) {
            throw new IllegalStateException(e.getMessage(), e);
        }
    }

    private static byte[] hexStringToByteArray(String s) {
        int len = s.length();
        byte[] data = new byte[len / 2];
        for (int i = 0; i < len; i += 2) {
            data[i / 2] = (byte) ((Character.digit(s.charAt(i), 16) << 4)
                    + Character.digit(s.charAt(i + 1), 16));
        }
        return data;
    }

}
