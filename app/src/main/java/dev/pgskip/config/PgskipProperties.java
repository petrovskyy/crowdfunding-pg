package dev.pgskip.config;

import org.springframework.boot.context.properties.ConfigurationProperties;

@ConfigurationProperties(prefix = "pgskip")
public class PgskipProperties {

    private String design = "single";
    private int partitionCount = 128;
    private Db db = new Db();

    public String getDesign() { return design; }
    public void setDesign(String design) { this.design = design; }

    public int getPartitionCount() { return partitionCount; }
    public void setPartitionCount(int partitionCount) { this.partitionCount = partitionCount; }

    public Db getDb() { return db; }
    public void setDb(Db db) { this.db = db; }

    public static class Db {
        private String host = "pgbouncer";
        private int port = 6432;
        private String name = "pgskip";
        private String user = "pgskip";
        private String pass = "pgskip";

        public String getHost() { return host; }
        public void setHost(String host) { this.host = host; }
        public int getPort() { return port; }
        public void setPort(int port) { this.port = port; }
        public String getName() { return name; }
        public void setName(String name) { this.name = name; }
        public String getUser() { return user; }
        public void setUser(String user) { this.user = user; }
        public String getPass() { return pass; }
        public void setPass(String pass) { this.pass = pass; }
    }
}
