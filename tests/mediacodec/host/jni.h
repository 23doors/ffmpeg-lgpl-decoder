/* What ffjni.h and mediacodec.c use of Android's jni.h, for the host build. */
#ifndef HOST_JNI_H
#define HOST_JNI_H
typedef void *jobject;
typedef void *jstring;
typedef void *jclass;
typedef void *jthrowable;
struct JNINativeInterface;
typedef const struct JNINativeInterface *JNIEnv;
struct JNINativeInterface {
    jobject (*NewGlobalRef)(JNIEnv *env, jobject obj);
    void (*DeleteGlobalRef)(JNIEnv *env, jobject obj);
};
#endif
