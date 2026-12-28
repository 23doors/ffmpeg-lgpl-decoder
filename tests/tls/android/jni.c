#include <jni.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "libavcodec/jni.h"

int tlsread_main(int argc, char **argv);

JNIEXPORT jint JNI_OnLoad(JavaVM *vm, void *reserved)
{
    av_jni_set_java_vm(vm, NULL);
    return JNI_VERSION_1_6;
}

JNIEXPORT jint JNICALL Java_TlsRead_run(JNIEnv *env, jclass type, jobjectArray args)
{
    int argc = (*env)->GetArrayLength(env, args) + 1, ret;
    char **argv = calloc(argc + 1, sizeof(*argv));

    argv[0] = strdup("tlsread");
    for (int i = 1; i < argc; i++) {
        jstring arg = (*env)->GetObjectArrayElement(env, args, i - 1);
        const char *text = (*env)->GetStringUTFChars(env, arg, NULL);
        argv[i] = strdup(text);
        (*env)->ReleaseStringUTFChars(env, arg, text);
    }
    ret = tlsread_main(argc, argv);
    fflush(NULL);
    return ret;
}
