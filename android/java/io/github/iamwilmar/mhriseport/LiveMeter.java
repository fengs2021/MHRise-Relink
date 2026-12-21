package io.github.iamwilmar.mhriseport;

import android.content.*;
import android.os.*;
import java.io.BufferedReader;
import java.io.FileReader;

// Foreground HUD only. Never opens a log or writes a sample to storage.
final class LiveMeter {
    private static native void meter(int temp,int mw);
    private final GameActivity game;
    private final HandlerThread thread=new HandlerThread("Rise HUD",android.os.Process.THREAD_PRIORITY_BACKGROUND);
    private final Handler worker;
    private volatile int generation;
    LiveMeter(GameActivity activity){
        game=activity;
        thread.start();
        worker=new Handler(thread.getLooper());
    }
    void pause(){generation++;worker.removeCallbacksAndMessages(null);}
    void close(){pause();thread.quitSafely();}
    void begin(){
        pause();
        final int id=generation;
        worker.post(new Runnable(){
            @Override public void run(){
                if(id!=generation)return;
                PowerSample sample=battery();
                if(id!=generation)return;
                try { meter(sample.temp,sample.mw); }
                catch(UnsatisfiedLinkError e) { /* native activity still loading */ }
                if(id==generation)worker.postDelayed(this,1000);
            }
        });
    }
    private static final int NA=Integer.MIN_VALUE;
    private static int read(String name){
        try(BufferedReader r=new BufferedReader(new FileReader("/sys/class/power_supply/battery/"+name))){
            return Integer.parseInt(r.readLine().trim());
        }catch(Exception ignored){return NA;}
    }
    private static int property(BatteryManager b,int key){
        try{return b.getIntProperty(key);}catch(Exception ignored){return NA;}
    }
    private boolean tryVoltage=true,tryCurrent=true;
    private PowerSample battery(){
        int t=NA,v=NA,a=NA,plug=-1,sv=NA,sa=NA;
        try{
            Intent i=game.registerReceiver(null,new IntentFilter(Intent.ACTION_BATTERY_CHANGED));
            if(i!=null){
                t=i.getIntExtra(BatteryManager.EXTRA_TEMPERATURE,NA);
                v=i.getIntExtra(BatteryManager.EXTRA_VOLTAGE,NA);
                plug=i.getIntExtra(BatteryManager.EXTRA_PLUGGED,-1);
            }
            BatteryManager bm=game.getSystemService(BatteryManager.class);
            a=property(bm,BatteryManager.BATTERY_PROPERTY_CURRENT_NOW);
            if(tryVoltage){sv=read("voltage_now");tryVoltage=sv!=NA;}
            if(tryCurrent){sa=read("current_now");tryCurrent=sa!=NA;}
        }catch(Exception ignored){}
        return new PowerSample(t,v,a,plug,sv,sa);
    }
}

final class PowerSample {
    final int temp,mw;
    PowerSample(int t,int v,int a,int plug,int sv,int sa){
        temp=t>=-400 && t<=1000 ? t : -999;
        // Some phones return whole volts and mA together.
        boolean coarse=v>=3 && v<=5;
        boolean directV=sv>=2500000 && sv<=9500000;
        int mv=directV ? sv/1000 : coarse ? v*1000 : v>=2500000 && v<=9500000 ? v/1000 : v;
        boolean validV=mv>=2500 && mv<=9500;
        boolean directA=sa!=Integer.MIN_VALUE && Math.abs(sa)>=10000 && Math.abs(sa)<=20000000;
        long ua=directA ? sa : a;
        boolean milli=!directA && coarse && Math.abs(ua)>=10 && Math.abs(ua)<=9999;
        if(milli)ua*=1000;
        boolean validA=Math.abs(ua)>=10000 && Math.abs(ua)<=20000000;
        double w=mv*Math.abs(ua)/1e9;
        boolean ok=plug==0 && validA && validV && w>=0.03 && w<=60;
        mw=plug>0 ? -2 : ok ? (int)Math.round(w*1000) : -1;
    }
}
